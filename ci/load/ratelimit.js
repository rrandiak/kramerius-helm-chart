import http from 'k6/http';
import { Rate } from 'k6/metrics';
import { sleep } from 'k6';

const state = JSON.parse(open('./gw-state.json'));
const globalRule = state.rules.find((r) => r.name === 'load-global');
const profileRule = state.rules.find((r) => r.name === 'load-profile');
const burst = 0.5;
const windowSeconds = globalRule.rl_window;
const durationSeconds = Number((__ENV.LOAD_DURATION || '30s').replace(/s$/, ''));
const windows = durationSeconds / windowSeconds;
const profileRun = __ENV.RATE_GROUP === 'profile';
const clientOffset = profileRun ? 20 : 0;
const globalExpected = 1 - ((windows + burst) * globalRule.rl_off) /
  (3 * globalRule.rl_off * windows);
// Every matching profile client uses the profile name as its shared bucket
// identity, so ten clients collectively offer 30x the profile's allowed rate.
const profileClients = 10;
const profileExpected = 1 - ((windows + burst) * profileRule.rl_off) /
  (3 * profileRule.rl_off * windows * profileClients);
const activeExpected = profileRun ? profileExpected : globalExpected;
const global429 = new Rate('global_429_share');
const profile429 = new Rate('profile_429_share');
const globalByClient = Array.from({ length: 10 }, (_, i) => new Rate(`global_429_client_${i + 1}`));
const profileByClient = Array.from({ length: profileClients }, (_, i) => new Rate(`profile_429_client_${i + 21}`));

const clientThresholds = {};
for (let i = 1; i <= 10; i++) {
  clientThresholds[`${profileRun ? 'profile' : 'global'}_429_client_${i + clientOffset}`] = [`rate>=${(activeExpected - 0.1).toFixed(3)}`, `rate<=${(activeExpected + 0.1).toFixed(3)}`];
}

export const options = {
  scenarios: {
    clients: { executor: 'constant-vus', vus: 10, duration: __ENV.LOAD_DURATION || '30s', exec: 'client' },
  },
  thresholds: {
    [profileRun ? 'profile_429_share' : 'global_429_share']:
      [`rate>=${(activeExpected - 0.1).toFixed(3)}`, `rate<=${(activeExpected + 0.1).toFixed(3)}`],
    ...clientThresholds,
  },
};

// For rate r=limit/window, GCRA's initial burst permits burst*limit extra
// requests; in W windows, allowed≈(W+burst)*limit. At 3x offered load per
// client the rejected share is 1-allowed/(3*limit*W*clients_sharing_identity).
// The small endpoint phase effect is covered by the ±10 percentage point band.
function send(id, isProfile) {
  const headers = { 'X-Forwarded-For': `198.51.100.${id}`, 'X-Load-Client': String(id) };
  if (isProfile) headers['X-Load-Profile'] = 'higher';
  const response = http.get(`${__ENV.GATEWAY_URL}/rate`, { headers });
  (isProfile ? profile429 : global429).add(response.status === 429);
  (isProfile ? profileByClient[id - 21] : globalByClient[id - 1]).add(response.status === 429);
  sleep(1 / (3 * (isProfile ? profileRule.rl_off : globalRule.rl_off) / windowSeconds));
}

export function client() { send(__VU + clientOffset, profileRun); }
