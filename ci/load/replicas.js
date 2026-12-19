import http from 'k6/http';
import { Rate } from 'k6/metrics';
import { sleep } from 'k6';

const urls = (__ENV.GATEWAY_URLS || '').split(',');
const rejected = new Rate('replica_rejected_share');
const state = JSON.parse(open('./replicas-state.json'));
const profile = __ENV.MODE === 'profile';
const rule = state.rules.find((item) => item.name === (profile ? 'load-profile' : 'load-global'));
const duration = Number((__ENV.LOAD_DURATION || '30s').replace(/s$/, ''));
const windows = duration / rule.rl_window;
const vus = profile ? 3 : 1;
const offeredRate = vus * 10;
const offeredMultiple = (vus * 10) / (rule.rl_off / rule.rl_window);
const expected = __ENV.MODE === 'non-peer' ? 1 :
  1 - ((windows + 0.5) * rule.rl_off) / (offeredMultiple * rule.rl_off * windows);
const syncSlack = (rule.rl_off / rule.rl_window) * state.syncIntervalSeconds /
  (offeredRate * duration);
const margin = 0.1 + (['global', 'profile', 'failover'].includes(__ENV.MODE) ? syncSlack : 0);
const lower = Math.max(0, expected - margin);
const upper = Math.min(1, expected + margin);
export const options = {
  scenarios: { clients: { executor: 'constant-vus', vus: __ENV.MODE === 'profile' ? 3 : 1,
    duration: __ENV.LOAD_DURATION || '10s' } },
  thresholds: { replica_rejected_share: [`rate>=${lower.toFixed(3)}`, `rate<=${upper.toFixed(3)}`] },
};

export default function () {
  const mode = __ENV.MODE;
  const peer = urls[(__ITER + __VU - 1) % urls.length];
  if (mode === 'non-peer') {
    const response = http.post(`${peer}:8081/_gw/sync`, '{}');
    rejected.add(response.status === 403);
    sleep(0.1);
    return;
  }
  const isProfile = mode === 'profile';
  const failover = mode === 'failover';
  const headers = { 'X-Forwarded-For': isProfile ? `198.51.100.${20 + __VU}` :
      (failover ? '198.51.100.40' : '198.51.100.10') };
  if (isProfile) headers['X-Load-Profile'] = 'higher';
  const response = http.get(`${peer}/rate`, { headers });
  rejected.add(response.status === 429);
  sleep(0.1);
}
