#!/bin/sh
# Mask common secret shapes on stdin before printing session output.
# Override with FLH_REDACT=/path/to/your/redactor.
exec sed -E \
  -e 's/(sk-(ant-)?[A-Za-z0-9_-]{8})[A-Za-z0-9_-]+/\1…[redacted]/g' \
  -e 's/(AKIA)[A-Z0-9]{16}/\1…[redacted]/g' \
  -e 's/(gh[pousr]_)[A-Za-z0-9]{20,}/\1…[redacted]/g' \
  -e 's/(AIza)[A-Za-z0-9_-]{30,}/\1…[redacted]/g' \
  -e 's/([Bb]earer )[A-Za-z0-9._-]{12,}/\1[redacted]/g' \
  -e 's/([0-9]{8,10}:)[A-Za-z0-9_-]{30,}/\1[redacted]/g'
