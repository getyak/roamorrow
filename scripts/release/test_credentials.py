import copy
import json
from pathlib import Path
import tempfile
import unittest
from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import ec, rsa
import credentials


class CredentialTransferTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.path = Path(self.temp.name) / 'recipient.pem'
        key = rsa.generate_private_key(public_exponent=65537, key_size=3072)
        credentials.private_write(self.path, key.private_bytes(serialization.Encoding.PEM,
            serialization.PrivateFormat.PKCS8, serialization.NoEncryption()))
        self.public = key.public_key().public_bytes(serialization.Encoding.PEM, serialization.PublicFormat.SubjectPublicKeyInfo)
        self.values = {'APP_STORE_CONNECT_API_KEY_ID': 'FIXTURE123',
            'APP_STORE_CONNECT_ISSUER_ID': '00000000-0000-0000-0000-000000000000',
            'APP_STORE_CONNECT_API_KEY_CONTENT': ec.generate_private_key(ec.SECP256R1()).private_bytes(
                serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption()).decode(),
            'DEVELOPMENT_TEAM': '6RG2F8YY59'}
        self.envelope = credentials.seal(self.values, self.public, '123', 'a' * 40)

    def decrypt(self, envelope=None, run='123'):
        return credentials.decrypt(envelope or self.envelope, self.path, run, 'a' * 40)

    def test_authenticated_roundtrip_contains_no_plaintext_credential(self):
        self.assertEqual(self.decrypt(), self.values)
        self.assertNotIn(self.values['APP_STORE_CONNECT_API_KEY_CONTENT'], json.dumps(self.envelope))

    def test_wrong_run_recipient_and_modified_ciphertext_are_rejected(self):
        with self.assertRaises(ValueError):
            self.decrypt(run='other-run')
        modified = copy.deepcopy(self.envelope)
        modified['metadata']['recipientSHA256'] = '0' * 64
        with self.assertRaises(ValueError):
            self.decrypt(modified)
        modified = copy.deepcopy(self.envelope)
        modified['metadata']['createdAt'] = modified['metadata']['createdAt'].replace('+00:00', '+00:01')
        with self.assertRaises(InvalidTag):
            self.decrypt(modified)

    def test_private_file_and_credential_scope_are_enforced(self):
        self.path.chmod(0o644)
        with self.assertRaises(ValueError):
            self.decrypt()
        with self.assertRaises(FileExistsError):
            credentials.private_write(self.path, b'overwrite')
        with self.assertRaises(ValueError):
            credentials.validate(dict(self.values, OTHER_PROJECT_TOKEN='fixture'))
