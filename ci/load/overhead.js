import http from 'k6/http';
import { Trend } from 'k6/metrics';
import { check, sleep } from 'k6';

const direct = new Trend('direct_ms');
const gateway = new Trend('gateway_ms');
const overhead = new Trend('overhead_ms');
export const options = {
  vus: 2,
  duration: __ENV.LOAD_DURATION || '30s',
  summaryTrendStats: ['med', 'p(95)', 'p(99)'],
  thresholds: {
    http_req_failed: ['rate<0.01'],
    'gateway_ms': ['p(95)<10'],
    'overhead_ms': ['p(95)<5'],
  },
};

export default function () {
  const d = http.get(`${__ENV.STUB_URL}/`);
  const g = http.get(`${__ENV.GATEWAY_URL}/`);
  direct.add(d.timings.duration);
  gateway.add(g.timings.duration);
  overhead.add(g.timings.duration - d.timings.duration);
  check(d, { 'direct stub answers': (r) => r.status === 200 });
  check(g, { 'gateway stub answers': (r) => r.status === 200 });
  sleep(0.1);
}

export function handleSummary(data) {
  const metric = (name) => data.metrics[name]?.values || {};
  const d = metric('direct_ms');
  const g = metric('gateway_ms');
  const o = metric('overhead_ms');
  const report = {
    direct_ms: { p50: d.med, p95: d['p(95)'], p99: d['p(99)'] },
    gateway_ms: { p50: g.med, p95: g['p(95)'], p99: g['p(99)'] },
    gateway_minus_direct_ms: { p50: o.med, p95: o['p(95)'], p99: o['p(99)'] },
  };
  return { stdout: `\nLatency baseline (ms)\n${JSON.stringify(report, null, 2)}\n` };
}
