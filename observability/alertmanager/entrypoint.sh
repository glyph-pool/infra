#!/bin/sh
# Render the Alertmanager config with the webhook from the container
# environment, then exec Alertmanager. Keeping this in a script avoids relying
# on Compose or Alertmanager environment expansion.
set -eu

: "${ALERT_WEBHOOK_URL:?ALERT_WEBHOOK_URL is required}"

# Escape sed replacement metacharacters so query strings survive.
ESCAPED=$(printf '%s' "$ALERT_WEBHOOK_URL" | sed 's/[\\/&#]/\\&/g')

sed "s#__ALERT_WEBHOOK_URL__#${ESCAPED}#g" \
  /etc/alertmanager/alertmanager.yml.tmpl > /tmp/alertmanager.yml

exec /bin/alertmanager \
  --config.file=/tmp/alertmanager.yml \
  --storage.path=/alertmanager \
  --web.listen-address=:9093
