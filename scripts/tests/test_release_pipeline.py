import os
import unittest
from unittest.mock import patch

from script_loader import load_script

asc = load_script('app-store-connect')


class StorePreparationTests(unittest.TestCase):
    def test_pending_release_is_preserved_without_any_store_mutation(self):
        record = {'id': 'pending', 'attributes': {'versionString': '3.73.0', 'appVersionState': 'PENDING_DEVELOPER_RELEASE'}}
        with patch.object(asc, 'api', return_value=[record]) as api:
            self.assertEqual(asc.draft_version('app', 'IOS', '3.73.1'), (None, False))
        self.assertEqual([call.args[0] for call in api.call_args_list], ['GET'])

    def test_numbers_include_uploads_that_are_not_processed_builds_yet(self):
        with patch.object(asc, 'api', side_effect=[
            [{'attributes': {'version': '3073000'}}, {'attributes': {'version': '1.5.12'}}],
            [{'attributes': {'cfBundleVersion': '3073002'}}],
        ]):
            self.assertEqual(asc.next_build_number('app'), 3073003)

    def test_upload_reconciliation_uses_exact_version_number_and_platform(self):
        existing = {'filter[cfBundleShortVersionString]': '3.73.1', 'filter[cfBundleVersion]': '3073001', 'filter[platform]': 'IOS'}

        def api(_method, path, **query):
            if path == 'apps/app/buildUploads' and all(query[name] == value for name, value in existing.items()):
                return [{'attributes': {'cfBundleVersion': '3073001', 'state': {'state': 'PROCESSING'}}}]
            return []

        with patch.object(asc, 'api', side_effect=api):
            self.assertTrue(asc.reconcile_upload('app', '3.73.1', '3073001', 'IOS', False))
            self.assertFalse(asc.reconcile_upload('app', '3.73.1', '3073001', 'MAC_OS', False))
            self.assertFalse(asc.reconcile_upload('app', '3.73.2', '3073001', 'IOS', False))

    def test_uncertain_upload_waits_for_apple_before_refusing_another_upload(self):
        with patch.dict(os.environ, {'APP_STORE_CONNECT_KEY_ID': 'fixture', 'APP_STORE_CONNECT_ISSUER_ID': 'fixture',
                'APP_STORE_CONNECT_KEY_PATH': 'fixture', 'APP_BUNDLE_ID': 'example'}), \
                patch.object(asc, 'api', side_effect=[[{'id': 'app'}], [], [], [], []]), \
                patch.object(asc.time, 'monotonic', side_effect=[0, 0, 901]), \
                patch.object(asc.time, 'sleep') as sleep, patch('builtins.print') as output:
            with self.assertRaisesRegex(SystemExit, 'do not upload again blindly'):
                asc.main('upload-state', 'MAC_OS', '3.73.1', '3073002', 'fenced')
            sleep.assert_called_once_with(20)
            output.assert_not_called()

    def test_unrecognized_historical_build_number_stops_reservation(self):
        with patch.object(asc, 'api', side_effect=[[{'attributes': {'version': '1.2b3'}}], []]):
            with self.assertRaisesRegex(SystemExit, 'unrecognized CFBundleVersion'):
                asc.next_build_number('app')
