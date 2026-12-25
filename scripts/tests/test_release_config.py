import importlib.util
import json
import unittest
from pathlib import Path

spec = importlib.util.spec_from_file_location(
    "release_config", Path(__file__).resolve().parents[1] / "release-config.py"
)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class ReleaseConfigurationTests(unittest.TestCase):

    def test_only_public_fields_are_allowed_in_a_release(self):
        module.validate(b'{"googleMapsAPIKey": "restricted-client-key", "codexGatewayPort": 8787}')
        for key in (
            "codexGatewayAuthToken",
            "openAIAPIKey",
            "azureSpeechAPIKey",
            "futureProviderKey",
        ):
            with (
                self.subTest(key=key),
                self.assertRaises((TypeError, ValueError)) as failure,
            ):
                module.validate(json.dumps({key: "synthetic-secret-value"}).encode())
            self.assertNotIn("synthetic-secret-value", str(failure.exception))

    def test_development_configuration_allows_only_the_gateway_token_beyond_public_fields(self):
        module.validate_development(b'{"codexGatewayAuthToken": "synthetic-token", "googleMapsAPIKey": "k"}')
        speech_fields = ("openAIAPIKey", "azureSpeechAPIKey")
        with self.assertRaises(ValueError) as failure:
            module.validate_development(
                json.dumps(dict.fromkeys(speech_fields, "synthetic-secret-value")).encode()
            )
        message = str(failure.exception)
        self.assertNotIn("synthetic-secret-value", message)
        for field in speech_fields:
            self.assertIn(field, message)

    def test_invalid_structure_and_port_fail(self):
        for value in ([], {"codexGatewayPort": 0}, {"codexGatewayPort": 65536}):
            with self.subTest(value=value), self.assertRaises((TypeError, ValueError)):
                module.validate(json.dumps(value).encode())
