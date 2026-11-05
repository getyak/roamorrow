"""Recipient-encrypted, same-project Apple publisher configuration transfer."""
import base64
import datetime
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import sys
import tempfile
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec, padding, rsa
from cryptography.hazmat.primitives.ciphers.aead import AESGCM

REPOSITORY = 'getyak/roamorrow'
FIELDS = {'APP_STORE_CONNECT_API_KEY_ID', 'APP_STORE_CONNECT_ISSUER_ID',
          'APP_STORE_CONNECT_API_KEY_CONTENT', 'DEVELOPMENT_TEAM'}


def private_write(path, data):
    path = Path(path).absolute()
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    parent = path.parent.lstat()
    if path.parent.is_symlink() or parent.st_uid != os.getuid() or stat.S_IMODE(parent.st_mode) != 0o700:
        raise ValueError('Unsafe private directory')
    # Link a completed private temporary file atomically, refusing replacement.
    with tempfile.NamedTemporaryFile(dir=path.parent) as stream:
        os.fchmod(stream.fileno(), 0o600)
        stream.write(data)
        stream.flush()
        os.fsync(stream.fileno())
        os.link(stream.name, path, follow_symlinks=False)


def public_fingerprint(key):
    return hashlib.sha256(key.public_bytes(serialization.Encoding.DER,
        serialization.PublicFormat.SubjectPublicKeyInfo)).hexdigest()


def validate(values):
    if set(values) != FIELDS or any(not isinstance(v, str) or not v for v in values.values()):
        raise ValueError('Unexpected credential schema')
    if not re.fullmatch('[A-Z0-9]{10}', values['APP_STORE_CONNECT_API_KEY_ID']):
        raise ValueError('Invalid key ID')
    if not re.fullmatch('[0-9a-fA-F-]{36}', values['APP_STORE_CONNECT_ISSUER_ID']):
        raise ValueError('Invalid issuer')
    if values['DEVELOPMENT_TEAM'] != '6RG2F8YY59':
        raise ValueError('Unexpected Apple team')
    key = serialization.load_pem_private_key(values['APP_STORE_CONNECT_API_KEY_CONTENT'].encode(), password=None)
    if not isinstance(key, ec.EllipticCurvePrivateKey) or not isinstance(key.curve, ec.SECP256R1):
        raise ValueError('Unexpected signing key')
    return values


def seal(values, public_pem, run_id, revision):
    validate(values)
    key = serialization.load_pem_public_key(public_pem)
    if not isinstance(key, rsa.RSAPublicKey) or key.key_size < 3072:
        raise ValueError('Strong RSA recipient required')
    meta = {'version': 1, 'repository': REPOSITORY, 'runId': run_id,
            'sourceRevision': revision, 'recipientSHA256': public_fingerprint(key),
            'createdAt': datetime.datetime.now(datetime.timezone.utc).isoformat()}
    aad = json.dumps(meta, sort_keys=True, separators=(',', ':')).encode()
    secret, nonce = os.urandom(32), os.urandom(12)
    encrypted = AESGCM(secret).encrypt(nonce, json.dumps(values).encode(), aad)
    wrapped = key.encrypt(secret, padding.OAEP(mgf=padding.MGF1(hashes.SHA256()), algorithm=hashes.SHA256(), label=None))
    return {'metadata': meta, 'wrappedKey': base64.b64encode(wrapped).decode(),
            'nonce': base64.b64encode(nonce).decode(), 'ciphertext': base64.b64encode(encrypted).decode()}


def decrypt(envelope, private_path, run_id, revision):
    path = Path(private_path)
    info = path.lstat()
    if path.is_symlink() or not path.is_file() or info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != 0o600:
        raise ValueError('Private key must be owned and mode0600')
    key = serialization.load_pem_private_key(path.read_bytes(), password=None)
    meta = envelope['metadata']
    if (meta['version'], meta['repository'], meta['runId'], meta['sourceRevision']) != (1, REPOSITORY, run_id, revision):
        raise ValueError('Wrong transfer provenance')
    if not isinstance(key, rsa.RSAPrivateKey) or public_fingerprint(key.public_key()) != meta['recipientSHA256']:
        raise ValueError('Wrong recipient')
    age = (datetime.datetime.now(datetime.timezone.utc) - datetime.datetime.fromisoformat(meta['createdAt'])).total_seconds()
    if not -300 <= age <= 3600:
        raise ValueError('Expired transfer')
    secret = key.decrypt(base64.b64decode(envelope['wrappedKey'], validate=True),
        padding.OAEP(mgf=padding.MGF1(hashes.SHA256()), algorithm=hashes.SHA256(), label=None))
    aad = json.dumps(meta, sort_keys=True, separators=(',', ':')).encode()
    plaintext = AESGCM(secret).decrypt(base64.b64decode(envelope['nonce'], validate=True),
        base64.b64decode(envelope['ciphertext'], validate=True), aad)
    return validate(json.loads(plaintext))


def main():
    action = sys.argv[1]
    if action == 'keygen':
        prefix = Path(sys.argv[2])
        key = rsa.generate_private_key(public_exponent=65537, key_size=3072)
        private_write(str(prefix) + '.pem', key.private_bytes(serialization.Encoding.PEM,
            serialization.PrivateFormat.PKCS8, serialization.NoEncryption()))
        private_write(str(prefix) + '.pub', key.public_key().public_bytes(serialization.Encoding.PEM,
            serialization.PublicFormat.SubjectPublicKeyInfo))
        print(json.dumps({'recipientSHA256': public_fingerprint(key.public_key())}))
    elif action == 'seal':
        envelope = seal({key: os.environ[key] for key in FIELDS}, os.environ['RECIPIENT_PUBLIC_KEY'].encode(),
                        os.environ['GITHUB_RUN_ID'], os.environ['GITHUB_SHA'])
        Path('release-credentials.encrypted.json').write_text(json.dumps(envelope))
        print('Saved only recipient-encrypted project publisher configuration.')
    elif action == 'import':
        private, encrypted, run_id, revision, destination = sys.argv[2:]
        values = decrypt(json.loads(Path(encrypted).read_text()), private, run_id, revision)
        private_write(destination, (json.dumps(values, indent=2) + '\n').encode())
        print('Project publisher configuration saved privately; values withheld.')
    else:
        raise ValueError('Unknown operation')


if __name__ == '__main__':
    try:
        main()
    except Exception as error:
        raise SystemExit('Credential transfer failed: ' + type(error).__name__ + '; values withheld')
