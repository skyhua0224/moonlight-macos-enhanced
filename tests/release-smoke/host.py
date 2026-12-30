"""One disposable loopback peer for the release client's pairing protocol."""
from datetime import datetime, timedelta, timezone
from hashlib import sha256
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from ipaddress import ip_address
from pathlib import Path
from secrets import compare_digest, token_bytes
import ssl
from urllib.parse import parse_qs, urlsplit
from xml.etree import ElementTree

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding, rsa
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes


FIXTURES = Path(__file__).resolve().parents[1] / 'fixtures'
LOOPBACK = '127.0.0.1'


class Peer:
    def __init__(self, directory):
        self.directory = directory
        self.stage = 'discover'
        self.key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
        name = x509.Name([x509.NameAttribute(x509.NameOID.COMMON_NAME, 'Loopback')])
        now = datetime.now(timezone.utc)
        self.cert = (x509.CertificateBuilder().subject_name(name).issuer_name(name)
                     .public_key(self.key.public_key()).serial_number(x509.random_serial_number())
                     .not_valid_before(now - timedelta(minutes=1)).not_valid_after(now + timedelta(hours=1))
                     .add_extension(x509.SubjectAlternativeName([x509.IPAddress(ip_address(LOOPBACK))]), False)
                     .sign(self.key, hashes.SHA256()))
        self.pem = self.cert.public_bytes(serialization.Encoding.PEM)
        identity = directory / 'identity.pem'
        identity.write_bytes(self.key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                                    serialization.NoEncryption()) + self.pem)
        self.tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        self.tls.load_cert_chain(identity)
        identity.unlink()
        self.tls.verify_mode = ssl.CERT_REQUIRED
        self.tls.verify_flags |= ssl.VERIFY_X509_PARTIAL_CHAIN

    def reply(self, path, query, secure):
        if path == '/serverinfo' and not secure and self.stage in ('discover', 'certificate'):
            info = ElementTree.parse(FIXTURES / 'host-cap1-serverinfo.xml').getroot()
            info.find('LocalIP').text = LOOPBACK
            self.stage = 'certificate'
            return ElementTree.tostring(info, encoding='utf-8')
        if path == '/applist' and secure and self.stage == 'paired':
            self.stage = 'complete'
            return (FIXTURES / 'host-cap2-applist.xml').read_bytes()
        if path != '/pair':
            raise ValueError('unexpected endpoint')
        result = ElementTree.Element('root', status_code='200')
        ElementTree.SubElement(result, 'paired').text = '1'
        if secure:
            if self.stage != 'confirm' or query.get('phrase') != ['pairchallenge']:
                raise ValueError('unexpected confirmation')
            self.stage = 'paired'
        else:
            self.exchange(query, result)
        return ElementTree.tostring(result)

    def exchange(self, query, result):
        def field(name):
            return bytes.fromhex(query[name][0])

        if self.stage == 'certificate' and query.get('phrase') == ['getservercert']:
            salt = field('salt')
            if len(salt) != 16:
                raise ValueError('invalid salt size')
            pin = self.directory / 'pin'
            key = sha256(salt + pin.read_bytes()).digest()[:16]
            pin.unlink()
            self.cipher = Cipher(algorithms.AES(key), modes.ECB())
            self.client = x509.load_pem_x509_certificate(field('clientcert'))
            ElementTree.SubElement(result, 'plaincert').text = self.pem.hex()
            self.stage = 'challenge'
        elif self.stage == 'challenge':
            challenge = self.cipher.decryptor().update(field('clientchallenge'))
            self.secret = token_bytes(16)
            self.challenge = token_bytes(16)
            digest = sha256(challenge + self.cert.signature + self.secret).digest()
            payload = self.cipher.encryptor().update(digest + self.challenge)
            ElementTree.SubElement(result, 'challengeresponse').text = payload.hex()
            self.stage = 'response'
        elif self.stage == 'response':
            self.response = self.cipher.decryptor().update(field('serverchallengeresp'))
            signature = self.key.sign(self.secret, padding.PKCS1v15(), hashes.SHA256())
            ElementTree.SubElement(result, 'pairingsecret').text = (self.secret + signature).hex()
            self.stage = 'verify'
        elif self.stage == 'verify':
            proof = field('clientpairingsecret')
            self.client.public_key().verify(proof[16:], proof[:16], padding.PKCS1v15(), hashes.SHA256())
            if not compare_digest(self.response, sha256(self.challenge + self.client.signature + proof[:16]).digest()):
                raise ValueError('incorrect response')
            self.tls.load_verify_locations(cadata=self.client.public_bytes(serialization.Encoding.DER))
            self.stage = 'confirm'
        else:
            raise ValueError('unexpected pairing stage')


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        url = urlsplit(self.path)
        try:
            body = self.server.peer.reply(url.path, parse_qs(url.query), isinstance(self.connection, ssl.SSLSocket))
        except Exception:
            self.send_error(400, 'Fixture rejected request')
            return
        self.send_response(200)
        self.send_header('Content-Type', 'application/xml; charset=utf-8')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def listener(peer, secure):
    server = ThreadingHTTPServer((LOOPBACK, 57984 if secure else 57989), Handler)
    server.peer = peer
    if secure:
        server.socket = peer.tls.wrap_socket(server.socket, server_side=True)
    return server
