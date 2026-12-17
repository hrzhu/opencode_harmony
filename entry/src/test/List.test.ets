import localUnitTest from './LocalUnit.test';
import pairingQrScannerTest from './PairingQrScanner.test';

export default function testsuite(): void {
  localUnitTest();
  pairingQrScannerTest();
}
