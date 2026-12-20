import base64
import json
import os
import unittest
from unittest.mock import MagicMock, patch

from cloudevents.http import CloudEvent

import main


def _make_pubsub_event(payload: dict) -> CloudEvent:
    encoded = base64.b64encode(json.dumps(payload).encode("utf-8")).decode("utf-8")
    attributes = {
        "type": "google.cloud.pubsub.topic.v1.messagePublished",
        "source": "//pubsub.googleapis.com/projects/test-project/topics/cap-billing-alert",
    }
    data = {
        "message": {
            "data": encoded,
            "messageId": "1234567890",
        }
    }
    return CloudEvent(attributes, data)


class StopBillingTest(unittest.TestCase):
    @patch("main.billing_v1.CloudBillingClient")
    def test_within_budget_takes_no_action(self, mock_client_cls):
        for payload in (
            {"costAmount": 50, "budgetAmount": 100},
            {"costAmount": 100, "budgetAmount": 100},
        ):
            with self.subTest(payload=payload):
                main.stop_billing(_make_pubsub_event(payload))
                mock_client_cls.assert_not_called()

    @patch.dict(os.environ, {"GOOGLE_CLOUD_PROJECT": "my-test-project"})
    @patch("main.billing_v1.CloudBillingClient")
    def test_over_budget_disables_billing(self, mock_client_cls):
        mock_client = MagicMock()
        mock_client.common_project_path.return_value = "projects/my-test-project"
        mock_client_cls.return_value = mock_client

        main.stop_billing(_make_pubsub_event({"costAmount": 2, "budgetAmount": 1}))

        mock_client.common_project_path.assert_called_once_with("my-test-project")
        mock_client.update_project_billing_info.assert_called_once()
        request = mock_client.update_project_billing_info.call_args[0][0]
        self.assertEqual(request.name, "projects/my-test-project")
        self.assertEqual(request.project_billing_info.billing_account_name, "")

    @patch.dict(os.environ, {}, clear=True)
    @patch("main.google.auth.default", return_value=(MagicMock(), "adc-project"))
    @patch("main.billing_v1.CloudBillingClient")
    def test_falls_back_to_adc_project_id(self, mock_client_cls, mock_auth_default):
        mock_client = MagicMock()
        mock_client.common_project_path.return_value = "projects/adc-project"
        mock_client_cls.return_value = mock_client

        main.stop_billing(_make_pubsub_event({"costAmount": 10, "budgetAmount": 5}))

        mock_auth_default.assert_called_once()
        mock_client.common_project_path.assert_called_once_with("adc-project")
        mock_client.update_project_billing_info.assert_called_once()

    @patch.dict(os.environ, {}, clear=True)
    @patch("main.google.auth.default", return_value=(MagicMock(), None))
    @patch("main.billing_v1.CloudBillingClient")
    def test_missing_project_id_raises(self, mock_client_cls, _mock_auth_default):
        with self.assertRaises(ValueError):
            main.stop_billing(_make_pubsub_event({"costAmount": 10, "budgetAmount": 5}))
        mock_client_cls.assert_not_called()


if __name__ == "__main__":
    unittest.main()
