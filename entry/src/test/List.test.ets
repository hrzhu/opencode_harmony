import localUnitTest from './LocalUnit.test';
import pairingQrScannerTest from './PairingQrScanner.test';
import chatEngineAndPermissionTest from './ChatEngineAndPermission.test';

export default function testsuite(): void {
  localUnitTest();
  pairingQrScannerTest();
  chatEngineAndPermissionTest();
}
