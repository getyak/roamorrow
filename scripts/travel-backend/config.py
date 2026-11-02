#!/usr/bin/env python3
"""Validate literal, project-scoped runtime configuration without printing it."""
import argparse
import os
from pathlib import Path
import re
import stat
import urllib.parse

ALLOWED={'POSTGRES_USER','POSTGRES_DB','POSTGRES_PASSWORD','HARNESS_DATABASE_URL','SUPABASE_URL','SUPABASE_ANON_KEY','HARNESS_RATE_LIMIT_PER_MIN','HARNESS_MAX_CONCURRENT_PER_USER','HARNESS_MAX_CONCURRENT_TOTAL'}
REQUIRED={'POSTGRES_USER','POSTGRES_DB','POSTGRES_PASSWORD','HARNESS_DATABASE_URL','SUPABASE_URL','SUPABASE_ANON_KEY'}


def load_runtime(path):
    p=Path(path)
    s=p.stat()
    if not p.is_absolute() or p.is_symlink() or not p.is_file() or s.st_uid!=os.getuid() or stat.S_IMODE(s.st_mode)!=0o600:
        raise ValueError('runtime file must be owned, absolute, regular and mode0600')
    values={}
    for line in p.read_text().splitlines():
        if not line.strip() or line.startswith('#'):continue
        if line!=line.strip() or not re.fullmatch(r'[A-Z][A-Z0-9_]*=[^\r\n]*',line):raise ValueError('noncanonical runtime line')
        key,_,value=line.partition('=')
        if key not in ALLOWED or key in values:raise ValueError('unsupported or duplicate runtime key: '+key)
        if any(c in value for c in ['$','"',"'",'#']):raise ValueError('runtime values must be literal and unquoted')
        values[key]=value
    if any(not values.get(key) for key in REQUIRED):raise ValueError('required runtime field missing')
    for key in ['POSTGRES_USER','POSTGRES_DB']:
        if not re.fullmatch(r'[a-z][a-z0-9_]{0,30}',values[key]):raise ValueError('invalid database identifier')
    if not re.fullmatch(r'[A-Za-z0-9_-]{32,128}',values['POSTGRES_PASSWORD']):raise ValueError('generated URL-safe database password required')
    expected='postgres://'+values['POSTGRES_USER']+':'+values['POSTGRES_PASSWORD']+'@db:5432/'+values['POSTGRES_DB']+'?sslmode=disable'
    if values['HARNESS_DATABASE_URL']!=expected:raise ValueError('private database must be the dedicated Compose service')
    origin=urllib.parse.urlsplit(values['SUPABASE_URL'])
    if origin.scheme!='https' or not origin.hostname or not origin.hostname.endswith('.supabase.co') or origin.username or origin.password or origin.path not in ['', '/'] or origin.query or origin.fragment:
        raise ValueError('approved Supabase HTTPS origin required')
    for key,maximum in [('HARNESS_RATE_LIMIT_PER_MIN',6),('HARNESS_MAX_CONCURRENT_PER_USER',2),('HARNESS_MAX_CONCURRENT_TOTAL',8)]:
        if key in values and (not values[key].isdigit() or not 1<=int(values[key])<=maximum):raise ValueError('public beta limit exceeds reviewed maximum: '+key)
    return values


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__);parser.add_argument('file');args=parser.parse_args()
    try:load_runtime(args.file)
    except (ValueError,OSError):raise SystemExit('Private runtime configuration rejected; values withheld')
    print('Private runtime configuration validated; values withheld')
