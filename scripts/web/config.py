"""Private, literal configuration for this project's local Web deployment."""
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import tempfile
from urllib.parse import urlsplit

PUBLIC = {
    'NEXT_PUBLIC_MAPBOX_TOKEN', 'NEXT_PUBLIC_POSTHOG_KEY', 'NEXT_PUBLIC_POSTHOG_HOST',
    'NEXT_PUBLIC_APP_STORE_URL', 'NEXT_PUBLIC_TESTFLIGHT_URL',
}
SERVER = {
    'SUPABASE_URL', 'SUPABASE_ANON_KEY', 'SUPABASE_SERVICE_ROLE_KEY',
    'VALHALLA_URL', 'NOMADS_PROXY_SECRET',
}


def private_file(path):
    p = Path(path)
    s = p.lstat()
    if not p.is_absolute() or not stat.S_ISREG(s.st_mode) or s.st_uid != os.getuid() or stat.S_IMODE(s.st_mode) != 0o600:
        raise ValueError('An owned, absolute, regular mode0600 file is required')
    return p


def literal_env(path):
    values = {}
    for line in private_file(path).read_text().splitlines():
        if not line or line.startswith('#'):
            continue
        if not re.fullmatch(r'[A-Z][A-Z0-9_]*=[^\r\n]*', line):
            raise ValueError('Use canonical KEY=value lines')
        key, _, value = line.partition('=')
        if key in values or not value or any(c in value for c in "$\"'#"):
            raise ValueError('Duplicate, empty or nonliteral field')
        values[key] = value
    return values


def https_origin(value):
    u = urlsplit(value)
    if u.scheme != 'https' or not u.hostname or u.username or u.password or u.path not in ('', '/') or u.query or u.fragment:
        raise ValueError('An HTTPS origin is required')
    return value.rstrip('/')


def load_config(path, identity_path):
    values = literal_env(path)
    if values.keys() - PUBLIC - SERVER:
        raise ValueError('Unsupported Web configuration field')
    required = {'NEXT_PUBLIC_MAPBOX_TOKEN', 'SUPABASE_URL', 'SUPABASE_ANON_KEY', 'SUPABASE_SERVICE_ROLE_KEY', 'NOMADS_PROXY_SECRET'}
    if required - values.keys():
        raise ValueError('Required production Web configuration is missing')
    if any(re.search(r'placeholder|existing_|replace_|actual_public_code', value, re.IGNORECASE) for value in values.values()):
        raise ValueError('Replace all example configuration values before publishing')
    identity = literal_env(identity_path)
    if any(values[key] != identity.get(key) for key in ('SUPABASE_URL', 'SUPABASE_ANON_KEY')):
        raise ValueError('Web identity must match this project\'s existing backend')
    https_origin(values['SUPABASE_URL'])
    if not urlsplit(values['SUPABASE_URL']).hostname.endswith('.supabase.co'):
        raise ValueError('Existing Supabase identity is required')
    if not re.fullmatch(r'pk\.[A-Za-z0-9._-]{20,}', values['NEXT_PUBLIC_MAPBOX_TOKEN']) or 'placeholder' in values['NEXT_PUBLIC_MAPBOX_TOKEN']:
        raise ValueError('Use this site\'s real public Mapbox token')
    if len(values['SUPABASE_SERVICE_ROLE_KEY']) < 20 or len(values['NOMADS_PROXY_SECRET']) < 16:
        raise ValueError('Required server credentials are incomplete')
    if 'NEXT_PUBLIC_POSTHOG_HOST' in values:
        https_origin(values['NEXT_PUBLIC_POSTHOG_HOST'])
    if 'VALHALLA_URL' in values:
        https_origin(values['VALHALLA_URL'])
    for key, host in [('NEXT_PUBLIC_APP_STORE_URL', 'apps.apple.com'), ('NEXT_PUBLIC_TESTFLIGHT_URL', 'testflight.apple.com')]:
        if key in values:
            u = urlsplit(values[key])
            if u.scheme != 'https' or u.hostname != host or u.username or u.password or u.query or u.fragment:
                raise ValueError('Use an actual public Apple distribution URL')
            pattern = r'/join/[A-Za-z0-9]+' if 'TESTFLIGHT' in key else r'/.*id[1-9][0-9]{5,}'
            if not re.fullmatch(pattern, u.path):
                raise ValueError('Use an actual public Apple distribution URL')
    return values


def public_config(values):
    public = {k: v for k, v in values.items() if k in PUBLIC}
    digest = hashlib.sha256(json.dumps(public, sort_keys=True, separators=(',', ':')).encode()).hexdigest()
    return public, digest


def write_private(path, content):
    """Replace atomically; callers hold the deployment lock."""
    p = Path(path)
    fd, name = tempfile.mkstemp(prefix=p.name + '.', suffix='.new', dir=p.parent)
    temporary = Path(name)
    try:
        with os.fdopen(fd, 'w') as stream:
            stream.write(content)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, p)
    finally:
        temporary.unlink(missing_ok=True)


def env_text(values):
    return ''.join(f'{key}={value}\n' for key, value in sorted(values.items()))
