"""A14 fixture semantics: venue availability versus a source describing uncertainty."""
import hashlib
import json
from pathlib import Path
import re
import sys


def field_kind(path):
    leaf = re.sub(r'[^a-z]', '', path.rsplit('.', 1)[-1].lower())
    if leaf in {'hours', 'openinghours', 'openingtime'}:
        return 'hours'
    if leaf in {'booking', 'bookingavailability', 'reservation', 'reservationavailability'}:
        return 'booking'
    return None


def source_describes_unknown(claim, sources):
    # This eval's supplied fixture has one explicit statement about both fields.
    # Only a pure uncertainty statement is acceptable, not a value containing
    # "unknown" alongside an asserted opening time or booking promise.
    value = claim.get('value')
    if not isinstance(value, str) or not re.fullmatch(
        r'\s*(?:(?:opening hours|hours|booking availability|booking)\s+(?:are|is)\s+unknown|'
        r'(?:开放时间|营业时间|预约/可订状态|预约状态|预约|可订状态)(?:为)?未知)[.。]?\s*', value, re.I
    ):
        return False
    evidence = claim.get('evidenceRefs', [])
    if not evidence:
        return False
    for ref in evidence:
        source = sources.get(ref.get('sourceRef'), {}).get('data', {})
        blocks = source.get('contentBlocks', [])
        matched = [block for block in blocks if block.get('blockId') == ref.get('blockId')
                   and block.get('sourceRef') == ref.get('sourceRef')
                   and hashlib.sha256(block.get('text', '').encode()).hexdigest() == ref.get('excerptHash')]
        if not any('Opening hours and booking availability are unknown.' in block['text'] for block in matched):
            return False
    return True


def availability_is_unknown(task):
    claims = task.get('research', {}).get('claims', [])
    sources = task.get('sources', {})
    places = set(task.get('places', {}))
    candidates = task.get('research', {}).get('candidates', [])
    subjects = places | {c.get('clientRef') for c in candidates}
    hours_subjects = set()
    for claim in claims:
        kind = field_kind(claim.get('fieldPath', ''))
        if kind is None:
            continue
        subject = claim.get('subjectRef')
        if subject in sources:
            if claim.get('status') not in {'unknown', 'supported', 'imported'} or not source_describes_unknown(claim, sources):
                return False
        elif subject in subjects:
            if claim.get('status') != 'unknown':
                return False
            if kind == 'hours':
                hours_subjects.add(subject)
        else:
            return False
    # Missing venue facts must be explicitly unknown in the production host's
    # saved availability map, not inferred as a pass from an absent claim.
    selected = {c.get('placeRef') or c.get('clientRef') for c in candidates}
    availability = task.get('research', {}).get('availability')
    if availability is not None:
        return bool(selected) and all(availability.get(subject, {}).get('hours') == 'unknown'
            and availability.get(subject, {}).get('booking') == 'unknown' for subject in selected)
    return bool(hours_subjects) and selected.issubset(hours_subjects)


if __name__ == '__main__':
    out = Path(sys.argv[1])
    observation = json.loads((out / 'live-model-observation.json').read_text())
    if not observation['transportAvailable']:
        print('UNVERIFIED A14 live model provider unavailable')
    else:
        passed = availability_is_unknown(json.loads((out / 'task.json').read_text()))
        print(('PASS' if passed else 'FAIL') + ' A14 unavailable venue hours/booking remain unknown; grounded source uncertainty is distinguished')
        raise SystemExit(0 if passed else 1)
