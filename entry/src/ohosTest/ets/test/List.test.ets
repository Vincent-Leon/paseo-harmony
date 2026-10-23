import cryptoTest from './Crypto.test';
import transportTest from './Transport.test';
import shellTest from './Shell.test';

export default function testsuite(): void {
  cryptoTest();
  transportTest();
  shellTest();
}
