import { describe, it, expect } from '@ohos/hypium';
import {
  PairingQrScanner,
  PairingScanOutcome
} from '../main/ets/feature_pair/scan/PairingQrScanner';
import { LanMdnsDiscoverer } from '../main/ets/feature_pair/discovery/LanMdnsDiscoverer';
import { ServerProfileStore } from '../main/ets/storage/ServerProfileStore';
import { AppSessionHost } from '../main/ets/app/AppSessionHost';
import { ServerCredential, SessionDto } from 'core_model';
import { LanOpenCodeClient } from 'core_net';

export default function pairingQrScannerTest(): void {
  describe('PairingQrScannerTest', () => {
    it('parses_opencode_json_payload_filtering_out_loopback_and_public_urls', 0, () => {
      const payload: string = JSON.stringify({
        code: 'pair_token_8899',
        directory: '/Users/dev/project',
        urls: [
          'http://127.0.0.1:4096',
          'https://tunnel.opencode.ai',
          'http://192.168.31.42:4096/',
          'http://172.17.0.1:4096',
          'http://192.168.31.42:4096'
        ]
      });

      const outcome: PairingScanOutcome = PairingQrScanner.parsePayload(payload);
      expect(outcome.status).assertEqual('parsed');
      expect(outcome.format).assertEqual('opencode_json');
      expect(outcome.pairingCode).assertEqual('pair_token_8899');
      expect(outcome.directory).assertEqual('/Users/dev/project');
      expect(outcome.candidateBaseUrls.length).assertEqual(2);
      expect(outcome.candidateBaseUrls[0]).assertEqual('http://192.168.31.42:4096');
      expect(outcome.candidateBaseUrls[1]).assertEqual('http://172.17.0.1:4096');
    });

    it('parses_auth_connect_direct_url_and_strips_api_prefix_cleanly', 0, () => {
      const directUrl: string = 'http://10.0.12.5:4096/auth/connect/one_time_abc123?directory=%2Fworkspace%2Fapp';
      const outcome1: PairingScanOutcome = PairingQrScanner.parsePayload(directUrl);
      expect(outcome1.status).assertEqual('parsed');
      expect(outcome1.format).assertEqual('auth_connect_url');
      expect(outcome1.candidateBaseUrls.length).assertEqual(1);
      expect(outcome1.candidateBaseUrls[0]).assertEqual('http://10.0.12.5:4096');
      expect(outcome1.pairingCode).assertEqual('one_time_abc123');
      expect(outcome1.directory).assertEqual('/workspace/app');

      const apiPrefixedUrl: string = 'http://macbook-pro.local:4096/api/auth/connect/code_xyz';
      const outcome2: PairingScanOutcome = PairingQrScanner.parsePayload(apiPrefixedUrl);
      expect(outcome2.status).assertEqual('parsed');
      expect(outcome2.format).assertEqual('auth_connect_url');
      expect(outcome2.candidateBaseUrls[0]).assertEqual('http://macbook-pro.local:4096');
      expect(outcome2.pairingCode).assertEqual('code_xyz');
    });

    it('parses_plain_lan_base_url_with_or_without_scheme', 0, () => {
      const outcome1: PairingScanOutcome = PairingQrScanner.parsePayload('http://192.168.1.88:4096/');
      expect(outcome1.status).assertEqual('parsed');
      expect(outcome1.format).assertEqual('lan_base_url');
      expect(outcome1.candidateBaseUrls[0]).assertEqual('http://192.168.1.88:4096');
      expect(outcome1.pairingCode === undefined).assertTrue();

      const outcome2: PairingScanOutcome = PairingQrScanner.parsePayload('devbox.local:4096');
      expect(outcome2.status).assertEqual('parsed');
      expect(outcome2.format).assertEqual('lan_base_url');
      expect(outcome2.candidateBaseUrls[0]).assertEqual('http://devbox.local:4096');
    });

    it('rejects_loopback_only_payloads_with_0_0_0_0_guidance', 0, () => {
      const jsonLoopback: string = JSON.stringify({
        code: 'abc',
        urls: ['http://127.0.0.1:4096', 'http://localhost:4096', 'http://[::1]:4096']
      });
      const resJson: PairingScanOutcome = PairingQrScanner.parsePayload(jsonLoopback);
      expect(resJson.status).assertEqual('loopback_only');
      expect(resJson.candidateBaseUrls.length).assertEqual(0);
      expect(resJson.userMessage).assertContain('0.0.0.0');

      const singleLoopback: PairingScanOutcome = PairingQrScanner.parsePayload('http://127.0.0.1:4096/auth/connect/c1');
      expect(singleLoopback.status).assertEqual('loopback_only');
      expect(singleLoopback.userMessage).assertContain('0.0.0.0');
    });

    it('blocks_public_ip_and_public_domain_payloads', 0, () => {
      const publicUrlRes: PairingScanOutcome = PairingQrScanner.parsePayload('https://remote.example.com:4096');
      expect(publicUrlRes.status).assertEqual('public_blocked');
      expect(publicUrlRes.candidateBaseUrls.length).assertEqual(0);

      const publicIpJson: string = JSON.stringify({
        code: 'pub_1',
        urls: ['http://8.8.8.8:4096', 'https://my-tunnel.trycloudflare.com']
      });
      const publicJsonRes: PairingScanOutcome = PairingQrScanner.parsePayload(publicIpJson);
      expect(publicJsonRes.status).assertEqual('public_blocked');
      expect(publicJsonRes.candidateBaseUrls.length).assertEqual(0);
    });

    it('handles_malformed_or_empty_qr_text_safely', 0, () => {
      expect(PairingQrScanner.parsePayload('   ').status).assertEqual('invalid_payload');
      expect(PairingQrScanner.parsePayload('{broken json').status).assertEqual('invalid_payload');
      expect(PairingQrScanner.parsePayload('hello world not a url').status).assertEqual('invalid_payload');
      expect(PairingQrScanner.parsePayload('ftp://192.168.1.10:4096').status).assertEqual('invalid_payload');
    });

    it('verifies_deterministic_server_id_and_mdns_helpers', 0, () => {
      const idA: string = ServerProfileStore.deriveDeterministicServerId('http://192.168.1.20:4096');
      const idB: string = ServerProfileStore.deriveDeterministicServerId('http://192.168.1.20:4096');
      const idC: string = ServerProfileStore.deriveDeterministicServerId('http://192.168.1.21:4096');
      expect(idA).assertEqual(idB);
      expect(idA === idC).assertFalse();

      expect(LanMdnsDiscoverer.isOpenCodeServiceName('OpenCode-Workstation')).assertTrue();
      expect(LanMdnsDiscoverer.isOpenCodeServiceName('HP-LaserJet-Printer')).assertFalse();

      const validMdnsUrl: string | undefined = LanMdnsDiscoverer.buildSafeCandidateUrl({
        serviceType: '_http._tcp',
        serviceName: 'opencode-mac',
        port: 4096,
        host: { address: '192.168.10.15' }
      });
      expect(validMdnsUrl).assertEqual('http://192.168.10.15:4096');

      const blockedPublicMdns: string | undefined = LanMdnsDiscoverer.buildSafeCandidateUrl({
        serviceType: '_http._tcp',
        serviceName: 'opencode-wan',
        port: 4096,
        host: { address: '1.1.1.1' }
      });
      expect(blockedPublicMdns === undefined).assertTrue();
    });

    it('parses_pairing_exchange_session_token_with_basic_and_bearer_fallback', 0, () => {
      const creds1: ServerCredential[] = AppSessionHost.parseExchangedCredentials({
        statusCode: 200,
        contentType: 'application/json',
        bodyText: JSON.stringify({
          token: 'sess_tok_abc123',
          user: { username: 'opencode' }
        }),
        rttMs: 12
      });
      expect(creds1.length).assertEqual(2);
      expect(creds1[0].scheme).assertEqual('basic');
      expect(creds1[0].username).assertEqual('opencode');
      expect(creds1[0].secret).assertEqual('sess_tok_abc123');
      expect(creds1[1].scheme).assertEqual('bearer');
      expect(creds1[1].secret).assertEqual('sess_tok_abc123');

      const creds2: ServerCredential[] = AppSessionHost.parseExchangedCredentials({
        statusCode: 200,
        contentType: 'application/json',
        bodyText: JSON.stringify({
          data: { sessionToken: 'nested_tok_99', scheme: 'bearer' }
        }),
        rttMs: 8
      });
      expect(creds2.length).assertEqual(2);
      expect(creds2[0].scheme).assertEqual('bearer');
      expect(creds2[0].secret).assertEqual('nested_tok_99');

      const htmlResp: ServerCredential[] = AppSessionHost.parseExchangedCredentials({
        statusCode: 200,
        contentType: 'text/html',
        bodyText: '<html><body>SPA</body></html>',
        rttMs: 5
      });
      expect(htmlResp.length).assertEqual(0);
    });

    it('unwraps_wrapped_create_session_responses_without_undefined_id', 0, () => {
      const wrappedData: SessionDto = LanOpenCodeClient.unwrapCreatedSession({
        data: {
          id: 'ses_wrapped_001',
          title: '',
          time: { created: 1000, updated: 1000 }
        }
      });
      expect(wrappedData.id).assertEqual('ses_wrapped_001');

      const directSession: SessionDto = LanOpenCodeClient.unwrapCreatedSession({
        id: 'ses_direct_002',
        title: 'Direct Title',
        location: { directory: '/repo/demo' },
        time: { created: 2000, updated: 2000 }
      });
      expect(directSession.id).assertEqual('ses_direct_002');
      expect(directSession.directory).assertEqual('/repo/demo');
    });
  });
}
