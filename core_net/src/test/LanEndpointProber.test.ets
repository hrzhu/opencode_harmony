import { describe, it, expect } from '@ohos/hypium';
import { HeaderDictionary } from '../main/ets/client/HttpHeaderUtils';
import { RcpRestClient } from '../main/ets/client/RcpRestClient';
import {
  LanEndpointProber,
  ProbeResponseVerdict,
  RankedEndpointCandidate
} from '../main/ets/probe/LanEndpointProber';
import { RcpSseTransport, SseHeaderVerdict } from '../main/ets/sse/RcpSseTransport';

export default function lanEndpointProberTest(): void {
  describe('LanEndpointProberTest', () => {
    it('ranks_same_slash24_subnet_first_and_demotes_docker_bridge_172_17', 0, () => {
      const localPhoneIps: string[] = ['192.168.31.55'];
      const candidates: string[] = [
        'http://172.17.0.1:4096',        // Docker 默认网桥 (-20)
        'http://[fd00::abcd]:4096',      // 私网 IPv6 (+5)
        'http://172.22.10.5:4096',       // 其他 172.16-31.* (+20)
        'http://workstation.local:4096', // mDNS .local (+30)
        'http://10.0.12.9:4096',         // 10.* (+50)
        'http://192.168.1.99:4096',      // 非同子网 192.168.* (+60)
        'http://192.168.31.120:4096'     // 同 /24 子网 (+100)
      ];

      const ranked: RankedEndpointCandidate[] = LanEndpointProber.rankCandidates(
        candidates,
        localPhoneIps,
        true
      );

      expect(ranked.length).assertEqual(7);

      expect(ranked[0].baseUrl).assertEqual('http://192.168.31.120:4096');
      expect(ranked[0].affinityScore).assertEqual(100);

      expect(ranked[1].baseUrl).assertEqual('http://192.168.1.99:4096');
      expect(ranked[1].affinityScore).assertEqual(60);

      expect(ranked[2].baseUrl).assertEqual('http://10.0.12.9:4096');
      expect(ranked[2].affinityScore).assertEqual(50);

      expect(ranked[3].baseUrl).assertEqual('http://workstation.local:4096');
      expect(ranked[3].affinityScore).assertEqual(30);

      expect(ranked[4].baseUrl).assertEqual('http://172.22.10.5:4096');
      expect(ranked[4].affinityScore).assertEqual(20);

      expect(ranked[5].baseUrl).assertEqual('http://[fd00::abcd]:4096');
      expect(ranked[5].affinityScore).assertEqual(5);

      expect(ranked[6].baseUrl).assertEqual('http://172.17.0.1:4096');
      expect(ranked[6].affinityScore).assertEqual(-20);
    });

    it('filters_out_public_endpoints_and_deduplicates_normalized_urls', 0, () => {
      const candidates: string[] = [
        'https://public.opencode.ai:4096',
        'http://8.8.8.8:4096',
        '192.168.50.10:4096/',
        'http://192.168.50.10:4096',
        'http://172.17.0.2:4096',
        'http://127.0.0.1:4096'
      ];

      // 扫码模式 allowLoopback = false：剔除公网与 127.0.0.1，去重 192.168.50.10
      const rankedNoLoopback: RankedEndpointCandidate[] = LanEndpointProber.rankCandidates(
        candidates,
        ['192.168.50.2'],
        false
      );

      expect(rankedNoLoopback.length).assertEqual(2);
      expect(rankedNoLoopback[0].baseUrl).assertEqual('http://192.168.50.10:4096');
      expect(rankedNoLoopback[0].affinityScore).assertEqual(100);
      expect(rankedNoLoopback[1].baseUrl).assertEqual('http://172.17.0.2:4096');
      expect(rankedNoLoopback[1].affinityScore).assertEqual(-20);
    });

    it('validates_probe_json_content_type_and_rejects_web_spa_html_200', 0, () => {
      const jsonHeaders: HeaderDictionary = {
        'Content-Type': 'application/json; charset=utf-8'
      };
      const okJson: ProbeResponseVerdict = LanEndpointProber.evaluateProbeResponse(200, jsonHeaders);
      expect(okJson.accepted).assertTrue();
      expect(okJson.requiresAuth).assertFalse();

      const htmlHeaders: HeaderDictionary = {
        'content-type': 'text/html; charset=utf-8'
      };
      const fakeHtml200: ProbeResponseVerdict = LanEndpointProber.evaluateProbeResponse(200, htmlHeaders);
      expect(fakeHtml200.accepted).assertFalse();

      const emptyHeaders: HeaderDictionary = {};
      const missingCt200: ProbeResponseVerdict = LanEndpointProber.evaluateProbeResponse(200, emptyHeaders);
      expect(missingCt200.accepted).assertFalse();

      const authRequired401: ProbeResponseVerdict = LanEndpointProber.evaluateProbeResponse(401, emptyHeaders);
      expect(authRequired401.accepted).assertTrue();
      expect(authRequired401.requiresAuth).assertTrue();

      const notFound404: ProbeResponseVerdict = LanEndpointProber.evaluateProbeResponse(404, jsonHeaders);
      expect(notFound404.accepted).assertFalse();
    });

    it('Applies_default_api_prefix_and_enforces_sse_event_stream_content_type', 0, () => {
      const defaultRest: RcpRestClient = new RcpRestClient({
        baseUrl: 'http://192.168.1.20:4096'
      });
      expect(defaultRest.getApiPrefix()).assertEqual('/api');
      expect(defaultRest.buildEndpointUrl('/session')).assertEqual('http://192.168.1.20:4096/api/session');
      defaultRest.close();

      const customNoPrefixRest: RcpRestClient = new RcpRestClient({
        baseUrl: 'http://192.168.1.20:4096',
        apiPrefix: ''
      });
      expect(customNoPrefixRest.getApiPrefix()).assertEqual('');
      expect(customNoPrefixRest.buildEndpointUrl('/session')).assertEqual('http://192.168.1.20:4096/session');
      customNoPrefixRest.close();

      const resolvedSse = RcpSseTransport.resolveTargetUrl({
        baseUrl: 'http://192.168.1.20:4096'
      });
      expect(resolvedSse.normalizedFullUrl).assertEqual('http://192.168.1.20:4096/api/event');

      const sseOkHeaders: HeaderDictionary = {
        'Content-Type': 'text/event-stream; charset=utf-8'
      };
      const sseConnected: SseHeaderVerdict = RcpSseTransport.evaluateResponseHeaders(200, sseOkHeaders);
      expect(sseConnected.outcome).assertEqual('connected');

      const sseHtmlHeaders: HeaderDictionary = {
        'content-type': 'text/html'
      };
      const sseHtmlFatal: SseHeaderVerdict = RcpSseTransport.evaluateResponseHeaders(200, sseHtmlHeaders);
      expect(sseHtmlFatal.outcome).assertEqual('fatal');
      expect(sseHtmlFatal.isAuthError).assertFalse();

      const sse401Fatal: SseHeaderVerdict = RcpSseTransport.evaluateResponseHeaders(401, {});
      expect(sse401Fatal.outcome).assertEqual('fatal');
      expect(sse401Fatal.isAuthError).assertTrue();

      const sse503Retry: SseHeaderVerdict = RcpSseTransport.evaluateResponseHeaders(503, {});
      expect(sse503Retry.outcome).assertEqual('retryable');
    });
  });
}
