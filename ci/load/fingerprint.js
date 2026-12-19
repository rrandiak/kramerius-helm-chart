import http from 'k6/http';
import { check, sleep } from 'k6';

export const options = {
  vus: 3,
  duration: __ENV.LOAD_DURATION || '30s',
  thresholds: { http_req_failed: ['rate<0.01'], http_req_duration: ['p(95)<5'] },
};

export default function () {
  const headers = {};
  for (let i = 0; i < 30; i++) headers[`X-Load-Header-${i}`] = `value-${i}`;
  const response = http.get(`${__ENV.GATEWAY_URL}/fingerprint`, { headers });
  check(response, { 'fingerprint request succeeds': (r) => r.status === 200 });
  sleep(0.1);
}
