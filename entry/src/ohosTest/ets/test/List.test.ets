import cryptoTest from './Crypto.test';
import transportTest from './Transport.test';

export default function testsuite(): void {
  cryptoTest();
  transportTest();
}
