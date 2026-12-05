"""Tests for the signing service's profiles and request handling. No Vault access: signing is a stand-in.

Run with: python3 -m unittest discover -s tools/signer
"""
import base64, http.client, json, threading, unittest
from http.server import ThreadingHTTPServer

import signer

ENV = {'SIGNER_TOKEN': 'a' * 40, 'KEY_ID': 'key-agreements', 'KEY_VERSION_ID': 'v-agreements'}
REGISTRAR = {'SIGNER_PROFILES': 'registrar', 'REGISTRAR_SIGNER_TOKEN': 'r' * 40,
             'REGISTRAR_KEY_ID': 'key-registrar', 'REGISTRAR_KEY_VERSION_ID': 'v-registrar'}


class Profiles(unittest.TestCase):
    def test_agreements_only_by_default(self):
        self.assertEqual([p[0] for p in signer.load_profiles(ENV)], ['agreements'])

    def test_named_profiles(self):
        profiles = signer.load_profiles({**ENV, **REGISTRAR})
        self.assertEqual([(p[0], p[2], p[3]) for p in profiles],
                         [('agreements', 'key-agreements', 'v-agreements'), ('registrar', 'key-registrar', 'v-registrar')])

    def test_tokens_must_differ(self):
        with self.assertRaises(ValueError):
            signer.load_profiles({**ENV, **REGISTRAR, 'REGISTRAR_SIGNER_TOKEN': 'a' * 40})

    def test_a_named_profile_needs_all_three_values(self):
        with self.assertRaises(KeyError):
            signer.load_profiles({**ENV, 'SIGNER_PROFILES': 'registrar'})

    def test_token_chooses_the_profile(self):
        profiles = signer.load_profiles({**ENV, **REGISTRAR})
        self.assertEqual(signer.profile_for('Bearer ' + 'r' * 40, profiles)[0], 'registrar')
        self.assertEqual(signer.profile_for('Bearer ' + 'a' * 40, profiles)[0], 'agreements')
        self.assertIsNone(signer.profile_for('Bearer nope', profiles))
        self.assertIsNone(signer.profile_for('', profiles))


class Service(unittest.TestCase):
    def setUp(self):
        self.calls = []

        def sign(key_id, key_version_id, alg, digest):
            self.calls.append((key_id, key_version_id, alg, digest))
            return base64.b64encode(b'sig-' + key_id.encode()).decode()

        handler = signer.make_handler(signer.load_profiles({**ENV, **REGISTRAR}), sign)
        self.server = ThreadingHTTPServer(('127.0.0.1', 0), handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()

    def post(self, token, body):
        conn = http.client.HTTPConnection('127.0.0.1', self.server.server_address[1])
        data = json.dumps(body).encode()
        conn.request('POST', '/sign', data, {'Authorization': f'Bearer {token}', 'Content-Type': 'application/json'})
        res = conn.getresponse()
        return res.status, json.loads(res.read())

    def test_registrar_token_signs_with_the_registrar_key_only(self):
        digest = base64.b64encode(b'\x01' * 32).decode()
        status, body = self.post('r' * 40, {'algorithm': 'sha256', 'digest': digest})
        self.assertEqual(status, 200)
        self.assertEqual(base64.b64decode(body['signature']), b'sig-key-registrar')
        self.assertEqual(self.calls, [('key-registrar', 'v-registrar', 'SHA_256_RSA_PKCS1_V1_5', b'\x01' * 32)])

    def test_agreements_token_still_signs_with_the_agreements_key(self):
        status, body = self.post('a' * 40, {'algorithm': 'sha256', 'digest': base64.b64encode(b'\x02' * 32).decode()})
        self.assertEqual(status, 200)
        self.assertEqual(base64.b64decode(body['signature']), b'sig-key-agreements')

    def test_unknown_token_and_bad_digest(self):
        self.assertEqual(self.post('x' * 40, {'algorithm': 'sha256', 'digest': ''})[0], 401)
        self.assertEqual(self.post('r' * 40, {'algorithm': 'sha256', 'digest': base64.b64encode(b'short').decode()})[0], 400)
        self.assertEqual(self.post('r' * 40, {'algorithm': 'md5', 'digest': ''})[0], 400)
        self.assertEqual(self.calls, [])


if __name__ == '__main__':
    unittest.main()
