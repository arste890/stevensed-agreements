"""StevensED Agreements signing service.

Signs a SHA-256 digest with an Oracle Cloud Vault key (HSM, not exportable), using the VM's instance principal.
Reachable only on the private Docker network and only with a shared token. Returns the raw RSA PKCS#1 v1.5
signature (base64).

Each token chooses one key, so a caller can sign only with the key it was given:
- KEY_ID, KEY_VERSION_ID and SIGNER_TOKEN are the StevensED Agreements key, as before.
- SIGNER_PROFILES lists further keys by name (for example "registrar" for the SIS's official records, "bursar" for
  Billing's family PDFs). Each named
  profile N reads N_KEY_ID, N_KEY_VERSION_ID and N_SIGNER_TOKEN (upper case). Tokens must all differ and be at least
  32 characters; the service does not start otherwise.
- SIGNER_RATE_PER_MINUTE (default 300) caps signatures per profile per minute; past it the service answers 429 and logs
  a warning, once a minute, so unusual volume is seen.
"""
import base64, hmac, json, logging, os, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

MIN_TOKEN = 32
MAX_BODY = 4096

ALGORITHMS = {'sha256': ('SHA_256_RSA_PKCS1_V1_5', 32), 'sha384': ('SHA_384_RSA_PKCS1_V1_5', 48),
              'sha512': ('SHA_512_RSA_PKCS1_V1_5', 64)}


def load_profiles(env):
    """The signing profiles from the environment: a list of (name, token bytes, key id, key version id)."""
    profiles = [('agreements', env['SIGNER_TOKEN'].encode(), env['KEY_ID'], env['KEY_VERSION_ID'])]
    for name in [n.strip() for n in env.get('SIGNER_PROFILES', '').split(',') if n.strip()]:
        p = name.upper()
        profiles.append((name, env[f'{p}_SIGNER_TOKEN'].encode(), env[f'{p}_KEY_ID'], env[f'{p}_KEY_VERSION_ID']))
    for name, token, _, _ in profiles:
        # An empty or blank token would let "Authorization: Bearer " sign with that key.
        if token != token.strip() or len(token) < MIN_TOKEN:
            raise ValueError(f'the {name} signer token must be at least {MIN_TOKEN} characters, with no spaces at either end')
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


class RateLimit:
    """At most `per_minute` signatures per profile in any 60 seconds; a warning is logged once a minute while over."""
    def __init__(self, per_minute, clock=time.monotonic):
        self.per_minute, self.clock, self.lock, self.times, self.warned = per_minute, clock, threading.Lock(), {}, {}

    def allow(self, name):
        with self.lock:
            now = self.clock()
            recent = [t for t in self.times.get(name, []) if now - t < 60]
            if len(recent) >= self.per_minute:
                self.times[name] = recent
                if now - self.warned.get(name, -60) >= 60:
                    self.warned[name] = now
                    logging.warning('unusual volume key=%s: over %d signatures a minute, refusing', name, self.per_minute)
                return False
            recent.append(now)
            self.times[name] = recent
            return True


def make_handler(profiles, sign, limit=None):
    """The HTTP handler. `sign(key_id, key_version_id, algorithm, digest)` returns the base64 signature."""
    limit = limit or RateLimit(300)

    class Handler(BaseHTTPRequestHandler):
        timeout = 10  # a client that stops sending is dropped, not waited on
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
                length = int(self.headers.get('Content-Length', ''))
            except ValueError:
                return self._send(411, {'error': 'length required'})
            if not 0 < length <= MAX_BODY:
                return self._send(413 if length > MAX_BODY else 400, {'error': 'bad request: body size'})
            try:
                req = json.loads(self.rfile.read(length))
                if not isinstance(req, dict) or not isinstance(req.get('algorithm'), str) or not isinstance(req.get('digest'), str):
                    raise ValueError('expected {"algorithm": string, "digest": string}')
                alg, size = ALGORITHMS[req['algorithm'].lower()]
                digest = base64.b64decode(req['digest'], validate=True)
                if len(digest) != size:
                    raise ValueError('digest length')
            except (KeyError, ValueError, TypeError) as e:  # bad JSON and bad base64 are ValueErrors too
                return self._send(400, {'error': f'bad request: {e}'})
            if not limit.allow(name):
                return self._send(429, {'error': 'too many requests'})
            try:
                sig = sign(key_id, key_version_id, alg, digest)
            except Exception as e:  # noqa: BLE001 the Vault client's service errors, and only those reach here
                logging.error('vault error key=%s %s', name, type(e).__name__)
                return self._send(502, {'error': 'vault unavailable'})
            logging.info('signed digest key=%s alg=%s', name, alg)
            self._send(200, {'signature': sig})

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
    limit = RateLimit(int(os.environ.get('SIGNER_RATE_PER_MINUTE', '300')))
    ThreadingHTTPServer(('0.0.0.0', 8000), make_handler(profiles, vault_signer(os.environ['CRYPTO_ENDPOINT']), limit)).serve_forever()
