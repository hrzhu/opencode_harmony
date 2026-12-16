import lanAddressGuardTest from './LanAddressGuard.test';
import sseStreamParserTest from './SseStreamParser.test';
import lanEndpointProberTest from './LanEndpointProber.test';

export default function testsuite(): void {
  lanAddressGuardTest();
  sseStreamParserTest();
  lanEndpointProberTest();
}
