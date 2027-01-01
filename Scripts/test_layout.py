import json
import sqlite3
import unittest

from import_state import extract


class LayoutTests(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(':memory:')
        self.addCleanup(self.db.close)
        self.db.execute('CREATE TABLE ItemTable (key TEXT, value BLOB)')

    def test_import_reads_only_widget_settings(self):
        for key, value in [
            ('ai-usage-widget-pos', json.dumps({'left': 120, 'top': 10, 'ignored': 100})),
            ('ai-usage-chart-claude', '1'), ('ai-usage-chartmode-claude', 'heat'),
            ('traffic-usage-chart-justmysocket', '0'), ('another-widget', 'unrelated')
        ]:
            self.db.execute('INSERT INTO ItemTable VALUES (?,?)', (key, value.encode('utf-16-le')))
        self.assertEqual(extract(self.db), {
            'ai': {'left': 120, 'top': 10, 'state': {'cards': {'claude': {'open': True, 'mode': 'heat'}}}},
            'traffic': {'state': {'cards': {'justmysocket': {'open': False, 'mode': 'bar'}}}}
        })

    def test_no_layout(self):
        self.assertEqual(extract(self.db), {})
