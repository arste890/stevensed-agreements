"""StevensED Agreements signing service.

Signs a SHA-256 digest with an Oracle Cloud Vault key (HSM, not exportable), using the VM's instance principal.
Reachable only on the private Docker network and only with a shared token. Returns the raw RSA PKCS#1 v1.5
signature (base64).

Each token chooses one key, so a caller can sign only with the key it was given:
- KEY_ID, KEY_VERSION_ID and SIGNER_TOKEN are the StevensED Agreements key, as before.
- SIGNER_PROFILES lists further keys by name (for example "registrar" for the SIS's official records, "bursar" for
  Billing's family PDFs). Each named
  profile N reads N_KEY_ID, N_KEY_VERSION_ID and N_SIGNER_TOKEN (upper case). Tokens must all differ.
"""
import base64, hmac, json, logging, os
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ALGORITHMS = {'sha256': ('SHA_256_RSA_PKCS1_V1_5', 32), 'sha384': ('SHA_384_RSA_PKCS1_V1_5', 48),
              'sha512': ('SHA_512_RSA_PKCS1_V1_5', 64)}


def load_profiles(env):
    """The signing profiles from the environment: a list of (name, token bytes, key id, key version id)."""
    profiles = [('agreements', env['SIGNER_TOKEN'].encode(), env['KEY_ID'], env['KEY_VERSION_ID'])]
    for name in [n.strip() for n in env.get('SIGNER_PROFILES', '').split(',') if n.strip()]:
        p = name.upper()
        profiles.append((name, env[f'{p}_SIGNER_TOKEN'].encode(), env[f'{p}_KEY_ID'], env[f'{p}_KEY_VERSION_ID']))
    tokens = [t for _, t, _, _ in profiles]
    if len(set(tokens)) != len(tokens):
        raise ValueError('signer tokens must all differ')
    return profiles


def profile_for(authorization, profiles):
    """The profile whose token matches the Authorization header, compared in constant time, or None."""
    given = authorization.encode()
    match = None
    for profile in profiles:
        if hmac.compare_digest(given, b'Bearer ' + profile[1]):
            match = profile
    return match


def make_handler(profiles, sign):
    """The HTTP handler. `sign(key_id, key_version_id, algorithm, digest)` returns the base64 signature."""
    class Handler(BaseHTTPRequestHandler):
        def _send(self, code, body):
            data = json.dumps(body).encode()
            self.send_response(code)
            self.send_header('Content-Type', 'application/json')
            self.send_header('Content-Length', str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):  # noqa: N802
            self._send(200, {'status': 'ok'}) if self.path == '/health' else self._send(404, {'error': 'not found'})

        def do_POST(self):  # noqa: N802
            if self.path != '/sign':
                return self._send(404, {'error': 'not found'})
            profile = profile_for(self.headers.get('Authorization', ''), profiles)
            if profile is None:
                return self._send(401, {'error': 'unauthorized'})
            name, _, key_id, key_version_id = profile
            try:
                req = json.loads(self.rfile.read(min(int(self.headers.get('Content-Length', 0)), 4096)))
                alg, size = ALGORITHMS[req['algorithm'].lower()]
                digest = base64.b64decode(req['digest'])
                if len(digest) != size:
                    raise ValueError('digest length')
                sig = sign(key_id, key_version_id, alg, digest)
                logging.info('signed digest key=%s alg=%s', name, alg)
                self._send(200, {'signature': sig})
            except (KeyError, ValueError) as e:
                self._send(400, {'error': f'bad request: {e}'})
            except Exception as e:  # noqa: BLE001 the Vault client's service errors
                logging.error('vault error key=%s %s', name, type(e).__name__)
                self._send(502, {'error': 'vault unavailable'})

        def log_message(self, *args):
            pass
    return Handler


def vault_signer(crypto_endpoint):
    import oci
    client = oci.key_management.KmsCryptoClient(
        {}, service_endpoint=crypto_endpoint, signer=oci.auth.signers.InstancePrincipalsSecurityTokenSigner())

    def sign(key_id, key_version_id, alg, digest):
        details = oci.key_management.models.SignDataDetails(
            message=base64.b64encode(digest).decode(), key_id=key_id, key_version_id=key_version_id,
            signing_algorithm=alg, message_type='DIGEST')
        return client.sign(details).data.signature
    return sign


if __name__ == '__main__':
    logging.basicConfig(level=logging.INFO, format='%(asctime)s %(levelname)s %(message)s')
    profiles = load_profiles(os.environ)
    logging.info('signing profiles: %s', ', '.join(name for name, _, _, _ in profiles))
    ThreadingHTTPServer(('0.0.0.0', 8000), make_handler(profiles, vault_signer(os.environ['CRYPTO_ENDPOINT']))).serve_forever()
