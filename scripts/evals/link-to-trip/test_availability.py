import copy
import importlib.util
import json
from pathlib import Path
import unittest

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location('availability', HERE / 'availability.py')
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class AvailabilityClassifierTests(unittest.TestCase):
    def setUp(self):
        self.task = json.loads((HERE / 'fixtures/a14-captured-uncertainty.json').read_text())['task']

    def check(self, task):
        return module.availability_is_unknown(task)

    def test_exact_captured_response_and_canonical_aliases_pass(self):
        self.assertTrue(self.check(self.task))
        for claim in self.task['research']['claims']:
            kind = module.field_kind(claim['fieldPath'])
            if kind:
                claim['fieldPath'] = kind
        self.assertTrue(self.check(self.task))

    def test_real_venue_supported_hours_fail(self):
        for claim in self.task['research']['claims']:
            if claim['subjectRef'] == 'eval-garden-a' and module.field_kind(claim['fieldPath']) == 'hours':
                claim.update(status='supported', value='09:00–18:00')
        self.assertFalse(self.check(self.task))

    def test_source_booking_promise_cannot_reuse_unknown_excerpt(self):
        for value in ['无需预约', '营业至18点，预约未知', 'Booking is unknown but no reservation required']:
            task = copy.deepcopy(self.task)
            for claim in task['research']['claims']:
                if module.field_kind(claim['fieldPath']) == 'booking':
                    claim['value'] = value
            self.assertFalse(self.check(task))

    def test_source_uncertainty_alone_is_insufficient(self):
        self.task['research']['claims'] = [c for c in self.task['research']['claims'] if c['subjectRef'] == 'src-eval']
        self.assertFalse(self.check(self.task))

    def test_source_uncertainty_needs_exact_grounding(self):
        for claim in self.task['research']['claims']:
            if claim['subjectRef'] == 'src-eval' and module.field_kind(claim['fieldPath']):
                claim['evidenceRefs'][0]['excerptHash'] = 'invalid'
        self.assertFalse(self.check(self.task))
