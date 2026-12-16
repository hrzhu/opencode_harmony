import { describe, it, expect } from '@ohos/hypium';
import { LanAddressGuard, LanGuardError, LanValidationResult } from '../main/ets/guard/LanAddressGuard';

export default function lanAddressGuardTest(): void {
  describe('LanAddressGuardTest', () => {
    it('allows_rfc1918_ipv4_and_loopback_by_default', 0, () => {
      const validUrls: string[] = [
        'http://10.0.0.1:4096',
        'http://10.255.255.254:4096/global/health',
        'http://172.16.0.1:4096',
        'http://172.31.255.254:4096',
        'https://192.168.1.108:4096/event',
        'http://127.0.0.1:4096'
      ];

      for (let i: number = 0; i < validUrls.length; i++) {
        const res: LanValidationResult = LanAddressGuard.validateUrl(validUrls[i]);
        expect(res.allowed).assertTrue();
        expect(res.reason).assertEqual('NONE');
      }
    });

    it('allows_private_ula_link_local_and_loopback_ipv6', 0, () => {
      const validIpv6Urls: string[] = [
        'http://[::1]:4096',
        'http://[fc00::1]:4096',
        'http://[fd12:3456:789a::10]:4096/session',
        'http://[fe80::1]:4096',
        'http://[fe80::a1b2%25wlan0]:4096'
      ];

      for (let i: number = 0; i < validIpv6Urls.length; i++) {
        const res: LanValidationResult = LanAddressGuard.validateUrl(validIpv6Urls[i]);
        expect(res.allowed).assertTrue();
      }
    });

    it('allows_localhost_and_mdns_dot_local_hostnames', 0, () => {
      expect(LanAddressGuard.validateUrl('http://localhost:4096').allowed).assertTrue();
      expect(LanAddressGuard.validateUrl('http://MacBook-Pro.local:4096').allowed).assertTrue();
      expect(LanAddressGuard.validateUrl('http://opencode.dev-lab.local:4096').allowed).assertTrue();

      const normalized: string = LanAddressGuard.normalizeBaseUrl('MacBook-Pro.local:4096/');
      expect(normalized).assertEqual('http://macbook-pro.local:4096');
    });

    it('blocks_loopback_when_allowLoopback_is_false_for_qr_pairing', 0, () => {
      const loopbackUrls: string[] = [
        'http://127.0.0.1:4096',
        'http://127.0.1.1:4096',
        'http://localhost:4096',
        'http://[::1]:4096'
      ];

      for (let i: number = 0; i < loopbackUrls.length; i++) {
        const res: LanValidationResult = LanAddressGuard.validateUrl(loopbackUrls[i], {
          allowLoopback: false
        });
        expect(res.allowed).assertFalse();
        expect(res.reason).assertEqual('LOOPBACK_DISALLOWED');
      }
    });

    it('blocks_all_public_ipv4_ipv6_domains_and_tunnels', 0, () => {
      const blockedUrls: string[] = [
        'http://8.8.8.8:4096',
        'https://1.1.1.1:443',
        'http://172.15.255.255:4096',
        'http://172.32.0.1:4096',
        'http://192.169.0.1:4096',
        'http://100.64.0.10:4096',
        'http://169.254.10.20:4096',
        'http://0.0.0.0:4096',
        'http://[2001:4860:4860::8888]:4096',
        'http://[240e:1234::1]:4096',
        'http://[fec0::1]:4096',
        'http://[::ffff:8.8.8.8]:4096',
        'https://opencode.ai',
        'https://my-session.ngrok-free.app',
        'https://demo.trycloudflare.com',
        'http://192-168-1-2.nip.io:4096',
        'http://.local:4096',
        'http://-invalid.local:4096'
      ];

      for (let i: number = 0; i < blockedUrls.length; i++) {
        const res: LanValidationResult = LanAddressGuard.validateUrl(blockedUrls[i]);
        expect(res.allowed).assertFalse();
        expect(res.reason).assertEqual('PUBLIC_ADDRESS_BLOCKED');
      }
    });

    it('blocks_ip_obfuscation_userinfo_spoofing_and_non_http_schemes', 0, () => {
      // 十进制单整数与八进制前导零绕过尝试
      expect(LanAddressGuard.validateUrl('http://2130706433:4096').allowed).assertFalse();
      expect(LanAddressGuard.validateUrl('http://012.0.0.1:4096').allowed).assertFalse();

      // URL 内嵌 userinfo authority 欺骗攻击
      const spoofRes: LanValidationResult = LanAddressGuard.validateUrl('http://192.168.1.1@8.8.8.8:4096');
      expect(spoofRes.allowed).assertFalse();
      expect(spoofRes.reason).assertEqual('USERINFO_NOT_ALLOWED');

      // 非 HTTP/HTTPS 协议拦截
      const wsRes: LanValidationResult = LanAddressGuard.validateUrl('ws://192.168.1.10:4096');
      expect(wsRes.allowed).assertFalse();
      expect(wsRes.reason).assertEqual('UNSUPPORTED_SCHEME');

      // assertSafeUrl 抛出 LanGuardError
      let threwGuardError: boolean = false;
      try {
        LanAddressGuard.assertSafeUrl('https://api.openai.com/v1');
      } catch (err) {
        if (err instanceof LanGuardError) {
          threwGuardError = true;
          expect(err.reason).assertEqual('PUBLIC_ADDRESS_BLOCKED');
        }
      }
      expect(threwGuardError).assertTrue();
    });
  });
}
