#!/usr/bin/env python3
"""Convert the private legacy export to SQL for an existing Harness database."""

import csv
import datetime
import json
import re
import sys
import uuid


BCRYPT = re.compile(r"\$2[aby]\$([0-9]{2})\$[./A-Za-z0-9]{53}\Z")


def timestamp(value):
    parsed = datetime.datetime.fromisoformat(value)
    if parsed.tzinfo is None:
        raise ValueError("Account timestamps must include their time zone")
    return parsed.isoformat()


def account_rows(snapshot):
    if snapshot.get("format") != "roamorrow-legacy-rehearsal-v1":
        raise ValueError("Unsupported legacy export")
    users = {str(uuid.UUID(user["id"])): user for user in snapshot["users"]}
    if not users or len(users) != len(snapshot["users"]):
        raise ValueError("Missing or duplicate original account IDs")
    apple_subjects = {}
    email_ids = set()
    for identity in snapshot["identities"]:
        owner = str(uuid.UUID(identity["user_id"]))
        if owner not in users:
            raise ValueError("Identity without an original account")
        if identity["provider"] == "email":
            email_ids.add(owner)
        elif identity["provider"] == "apple":
            subject = identity["provider_id"]
            if not subject or identity["identity_data"]["sub"] != subject or owner in apple_subjects:
                raise ValueError("Invalid or ambiguous Apple subject")
            apple_subjects[owner] = subject
        else:
            raise ValueError("Unsupported identity provider in export")
    for owner, user in users.items():
        if user.get("is_anonymous") or user.get("is_sso_user"):
            raise ValueError("Unexpected anonymous or SSO identity")
        email = user["email"].strip().lower()
        if not email or not user["email_confirmed_at"]:
            raise ValueError("Account has no verified email")
        password = user.get("encrypted_password") or ""
        if password:
            match = BCRYPT.fullmatch(password)
            if not match or not 8 <= int(match[1]) <= 14 or owner not in email_ids:
                raise ValueError("Unsupported migrated password hash")
        apple = apple_subjects.get(owner, "")
        if not password and not apple:
            raise ValueError("Account has no supported sign-in method")
        # A migration must preserve blocks. An operator can review an expired
        # provider ban before enabling this account on the new service.
        disabled = user.get("deleted_at") or user.get("banned_until")
        yield owner, email, timestamp(user["email_confirmed_at"]), password, apple, timestamp(disabled) if disabled else ""


def write_sql(rows, output):
    output.write("""SET LOCAL log_error_verbosity = terse;
CREATE TEMP TABLE incoming_accounts (LIKE harness.accounts INCLUDING CONSTRAINTS) ON COMMIT DROP;
COPY incoming_accounts (id,email,email_verified_at,password_hash,apple_subject,disabled_at) FROM stdin WITH (FORMAT csv);
""")
    csv.writer(output, lineterminator="\n").writerows(rows)
    output.write("""\\.
LOCK TABLE harness.accounts IN SHARE ROW EXCLUSIVE MODE;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM incoming_accounts i JOIN harness.accounts a ON a.id=i.id
                WHERE (i.email,i.email_verified_at,i.password_hash,i.apple_subject,i.disabled_at)
                   IS DISTINCT FROM (a.email,a.email_verified_at,a.password_hash,a.apple_subject,a.disabled_at)) THEN
        RAISE EXCEPTION 'Existing account differs from the imported identity';
    END IF;
END $$;
INSERT INTO harness.accounts
SELECT i.* FROM incoming_accounts i WHERE NOT EXISTS (SELECT 1 FROM harness.accounts a WHERE a.id=i.id);
SELECT count(*) AS verified_import_identities FROM incoming_accounts i JOIN harness.accounts a ON a.id=i.id;
""")


if __name__ == "__main__":
    try:
        accounts = list(account_rows(json.load(sys.stdin)))
    except (KeyError, TypeError, AttributeError, ValueError):
        sys.exit("Legacy account export failed validation")
    write_sql(accounts, sys.stdout)
