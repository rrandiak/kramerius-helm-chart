import http from 'k6/http';
import { check, sleep } from 'k6';

export const options = {
  vus: 4,
  duration: __ENV.LOAD_DURATION || '30s',
  thresholds: { http_req_failed: ['rate<0.01'], http_req_duration: ['p(95)<10'] },
};

export default function () {
  const response = http.get(`${__ENV.GATEWAY_URL}/`, { headers: { 'X-Forwarded-For': `198.51.100.${__VU}` } });
  check(response, { 'gateway remains available while Redis is down': (r) => r.status === 200 });
  sleep(0.1);
}
