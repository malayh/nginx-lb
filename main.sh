#!/bin/bash
ROUTES_DIR="/etc/nginx/routes"
STREAMS_DIR="/etc/nginx/streams"
CONFIG_FILE="/etc/nginx/config.json"
RESOLVER_IP=""
EMAIL=""

mkdir -p "/etc/nginx";
mkdir -p "$STREAMS_DIR";

test -f "$CONFIG_FILE" || { echo "Config file not found at $CONFIG_FILE"; exit 1; }
test "$(jq empty "$CONFIG_FILE" 2>&1)" == "" || { echo "Invalid JSON config file!"; exit 1; }

RESOLVER_IP=$(jq -r '.resolver' "$CONFIG_FILE")
EMAIL=$(jq -r '.email' "$CONFIG_FILE")


[ -z "$RESOLVER_IP" ] && { echo "Resolver IP not found in config!"; exit 1; }
[ -z "$EMAIL" ] && { echo "Email not found in config!"; exit 1; }


function getRouteConfig() {
    cat route.template | awk -v host="$1" -v upstream="$2"  -v resolver="$RESOLVER_IP" \
        -v maxbody="$3" -v buffering="$4" -v timeout="$5" '
    {
        gsub(/MAX_BODY_SIZE/, maxbody);
        gsub(/REQUEST_BUFFERING/, buffering);
        gsub(/PROXY_TIMEOUT/, timeout);
        gsub(/HOST/, host);
        gsub(/UPSTREAM/, upstream);
        gsub(/RESOLVER/, resolver);
        print;
    }'
}

# Route files live in a persistent volume and certbot edits them in place to add
# TLS, so existing files are never regenerated. Instead, on every start, bring the
# tunable directives of an existing file in line with config.json.
function syncRouteSettings() {
    local file="$1" maxbody="$2" buffering="$3" timeout="$4"
    local pair directive value

    sed -i -E "s/^([[:space:]]*client_max_body_size)[[:space:]]+[^;]*;/\1 $maxbody;/" "$file"

    for pair in "proxy_request_buffering:$buffering" "proxy_read_timeout:$timeout" "proxy_send_timeout:$timeout"; do
        directive="${pair%%:*}"; value="${pair#*:}"
        if grep -qE "^[[:space:]]*$directive[[:space:]]" "$file"; then
            sed -i -E "s/^([[:space:]]*$directive)[[:space:]]+[^;]*;/\1 $value;/" "$file"
        else
            sed -i -E "s/^([[:space:]]*)(proxy_http_version[[:space:]]+1\.1;)/\1\2\n\1$directive $value;/" "$file"
        fi
    done
}

function getStreamConfig() {
    cat stream.template | awk -v port="$1" -v upstream="$2" -v resolver="$RESOLVER_IP" '
    {
        gsub(/PORT/, port);
        gsub(/UPSTREAM/, upstream);
        gsub(/RESOLVER/, resolver);
        print;
    }'
}

function createRoutes() {
    # Optional per-route settings (defaults match the previous hardcoded/nginx defaults):
    #   max_body_size      client_max_body_size, "0" = unlimited   (default "75M")
    #   request_buffering  false streams uploads to the upstream   (default true)
    #   timeout            proxy read/send timeout                 (default "60s")
    jq -r '.routes[] | select(.type == null or .type == "http")
        | "\(.host) \(.upstream) \(.max_body_size // "75M") \(if .request_buffering == false then "off" else "on" end) \(.timeout // "60s")"' \
        $CONFIG_FILE | while read -r host upstream maxbody buffering timeout; do
        if test -f "$ROUTES_DIR/$host.conf"; then
            echo "Route for $host exists, syncing settings (max_body_size=$maxbody request_buffering=$buffering timeout=$timeout)";
            syncRouteSettings "$ROUTES_DIR/$host.conf" "$maxbody" "$buffering" "$timeout";
            continue;
        fi
        echo "Creating route for $host -> $upstream";
        getRouteConfig "$host" "$upstream" "$maxbody" "$buffering" "$timeout" > "$ROUTES_DIR/$host.conf";
    done;
}

function createStreams() {
    jq -r '.routes[] | select(.type == "tcp") | "\(.host) \(.upstream)"' $CONFIG_FILE | while read -r host upstream; do
        test -f "$STREAMS_DIR/$host.conf" && { echo "Stream for $host already exists, skipping..."; continue; }
        port="${upstream##*:}"
        echo "Creating stream for $host on :$port -> $upstream";
        getStreamConfig "$port" "$upstream" > "$STREAMS_DIR/$host.conf";
    done;
}

function getCerts() {
    jq -r '.routes[] | select(.type == null or .type == "http") | "\(.host) \(.upstream)"' $CONFIG_FILE | while read -r host upstream; do
        echo "Getting cert for $host";
        certbot --nginx --agree-tos --non-interactive -m $EMAIL -d $host || {
            echo "Failed to get cert for $host";
            continue;
        }
        nginx -s reload;
        echo "Successfully obtained cert for $host";
    done;
}

function renewCerts() {
    echo "Attempting to renew certificates...";
    certbot renew --nginx --non-interactive && nginx -s reload;
}


function main() {
    createRoutes;
    createStreams;
    nginx;
    sleep 5;

    while true; do
        getCerts;
        renewCerts;
        echo "Sleeping for 24 hours before next cert renewal attempt.";
        sleep 86400;
    done
}

main


