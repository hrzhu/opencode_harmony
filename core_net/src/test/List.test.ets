import lanAddressGuardTest from './LanAddressGuard.test';
import sseStreamParserTest from './SseStreamParser.test';
import lanEndpointProberTest from './LanEndpointProber.test';
import openCodeV2ProtocolTest from './OpenCodeV2Protocol.test';

export default function testsuite(): void {
  lanAddressGuardTest();
  sseStreamParserTest();
  lanEndpointProberTest();
  openCodeV2ProtocolTest();
}
