import localUnitTest from './LocalUnit.test';
import pairingQrScannerTest from './PairingQrScanner.test';
import chatEngineAndPermissionTest from './ChatEngineAndPermission.test';
import unifiedDiffParserTest from './UnifiedDiffParser.test';

export default function testsuite(): void {
  localUnitTest();
  pairingQrScannerTest();
  chatEngineAndPermissionTest();
  unifiedDiffParserTest();
}
