#!/bin/sh
# Fake data only. Replace this collector with your own local measurements.
cat <<'JSON'
{"key":"example","title":"Example","rows":[{"label":"items","today":12,"yesterday":9,"d7":70,"total":900}],"now":3,"note":"Fake example data"}
JSON
