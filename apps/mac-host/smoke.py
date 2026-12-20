"""Disposable Compose acceptance. No model calls, real credentials or personal records."""
import base64
import json
import os
from pathlib import Path
import secrets
import subprocess
import time
import urllib.error
import urllib.request

def key():
    return base64.b64encode(secrets.token_bytes(32)).decode()

project = "roamorrow-smoke-" + secrets.token_hex(5)
env = dict(HOME=os.environ["HOME"], PATH=os.environ["PATH"], RM_API_PORT="", RM_DATABASE=secrets.token_hex(24), RM_TOKEN=key(), RM_SYNC=key(),
           RM_PEER=key(), RM_MODEL_URL="https://fixture.invalid/v1", RM_MODEL_NAME="test-model", RM_MODEL_KEY="sk-fixture-" + secrets.token_hex(18))
def compose(*args, payload=None, expected=True):
    p = subprocess.run(["docker","compose","-p",project,"-f",str(Path(__file__).with_name("compose.yaml")),*args],
                       env=env, input=json.dumps(payload).encode() if payload else None,
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if (p.returncode == 0) != expected:
        raise RuntimeError("Unexpected Compose status at " + args[0])
    return p.stdout

class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self,*args):
        return None

def request(path, body=None, token=None, expected=200):
    headers={"Content-Type":"application/json"}
    if token:
        headers["Authorization"]="Bearer " + token
    req=urllib.request.Request(origin+path,
        data=json.dumps(body).encode() if body is not None else None,headers=headers)
    try:
        response=urllib.request.build_opener(urllib.request.ProxyHandler({}),NoRedirect()).open(req,timeout=8)
    except urllib.error.HTTPError as e:
        response=e
    with response:
        assert response.status==expected, (path,response.status)
        return json.loads(response.read() or b"{}")

def ready():
    for _ in range(40):
        try:
            if request("/readyz")["status"]=="ready":return
        except (OSError,AssertionError):
            pass
        time.sleep(1)
    raise RuntimeError("API not ready")

try:
    compose("up","-d","--pull","never","--wait","--wait-timeout","120")
    origin="http://"+compose("port","api","8080").decode().strip()
    assert origin.startswith("http://127.0.0.1:")
    ready()
    assert request("/auth/v1/settings")["private_server"]
    print("isolated private stack ready",flush=True)
    pwd,first,ticket=f"{secrets.randbelow(10**6):06d}",secrets.token_urlsafe(32),secrets.token_urlsafe(32)
    pair=("exec","-T","api","/app/api-server","private-pair")
    compose(*pair,payload=dict(password="12345",ticket=first),expected=False)
    compose(*pair,payload=dict(password=pwd,ticket=first))
    compose(*pair,payload=dict(password="wrong-owner-password",ticket=ticket),expected=False)
    compose(*pair,payload=dict(password=pwd,ticket=ticket))
    redeem="/auth/v1/token?grant_type=private_pair"
    request(redeem,dict(ticket=first),expected=401)
    a=request(redeem,dict(ticket=ticket))
    request(redeem,dict(ticket=ticket),expected=401)
    b=request("/auth/v1/token?grant_type=password",dict(email="owner@private.invalid",password=pwd))
    assert a["user"]["id"]==b["user"]["id"]
    brief=request("/v1/agent/daily-brief/capabilities",token=a["access_token"])
    assert brief["available"] and brief["worker"] and not brief["push"]
    capabilities="/v1/harness/companion-runs/capabilities"
    def catalog():
        c=request(capabilities, token=a["access_token"])
        assert c["available"] and c["catalog_version"] == 2 and c["runtime"] == "dsh_openai"
        assert {"get_current_location", "search_device_dining", "get_map_context", "resolve_search_area", "list_map_experiences",
                "list_saved_places", "get_place_details", "filter_visible", "recall_memory"} <= set(c["tools"]["device"])
        assert "preview_memory_change" in c["tools"]["presentation"]
        assert "request_location_consent" not in c["tools"]["presentation"]
        return set(c["tools"]["server"])
    basic={"get_recent_routes","get_traveler_profile"}
    assert catalog()==basic and not brief["cafes"]
    assert not request("/v1/harness/voice",token=a["access_token"])["doubao"]
    def reload_api():
        global origin
        compose("up","-d","--no-deps","--pull","never","api")
        origin="http://"+compose("port","api","8080").decode().strip()
        assert origin.startswith("http://127.0.0.1:")
        ready()
    env.update(RM_TOOL_HARNESS_DAILY_BRIEF_OVERPASS_URL="https://fixture.invalid/api/interpreter",
               RM_TOOL_TAVILY_API_KEY="fixture", RM_TOOL_TIKHUB_API_KEY="fixture",
               RM_TOOL_GOOGLE_ROUTES_API_KEY="fixture", RM_TOOL_DOUBAO_ASR_APP_ID="fixture",
               RM_TOOL_DOUBAO_ASR_ACCESS_TOKEN="fixture")
    reload_api()
    full=basic|{"search_places","web_search","find_local_events","get_city_kit","search_travel_posts","plan_public_route"}
    assert catalog()==full-{"plan_public_route"}
    assert not request("/v1/harness/voice",token=a["access_token"])["doubao"]
    env.update(RM_TOOL_HARNESS_GOOGLE_ROUTES_ACCOUNT=a["user"]["id"], RM_TOOL_HARNESS_DOUBAO_ACCOUNT=a["user"]["id"])
    reload_api()
    assert catalog()==full
    assert request("/v1/harness/voice",token=a["access_token"])["doubao"]
    assert request("/v1/agent/daily-brief/capabilities",token=a["access_token"])["cafes"]
    print("All eight server tools, scoped grants, device/presentation catalogs and voice passed",flush=True)
    print("QR rotation, one-use, owner protection and password login passed",flush=True)
    sync="/v1/harness/personal/sync"
    record="trip.fixture"
    def edit(hour):
        return {record:base64.b64encode(json.dumps({"lunch":hour,"tea":15}).encode()).decode()}
    def update(session,version,changes):
        return request(sync,dict(domain="trips",revision=version,changes=changes),session["access_token"])
    assert update(a,0,edit(12))["revision"]==1
    assert update(b,0,{})["records"]==edit(12)
    assert update(b,1,edit(12.5))["revision"]==2
    assert not update(a,1,edit(13))["applied"]
    compose("restart","api")
    origin="http://"+compose("port","api","8080").decode().strip()
    assert origin.startswith("http://127.0.0.1:")
    ready()
    assert update(a,1,{})["records"]==edit(12.5)
    compose("stop","agent-worker")
    assert request("/auth/v1/user",token=b["access_token"])["id"]==b["user"]["id"]
    c=request("/auth/v1/token?grant_type=refresh_token",{"refresh_token":a["refresh_token"]})
    request("/auth/v1/logout?scope=local",{},c["access_token"],expected=204)
    request("/auth/v1/user",token=c["access_token"],expected=401)
    print("cross-session sync, stale write rejection, API restart, worker outage, refresh and logout passed")
finally:
    compose("down","--volumes")
