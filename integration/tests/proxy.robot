*** Settings ***
Library    RequestsLibrary
Library    Collections
Library    Process
Library    String

Suite Setup    Wait For NetBird Connection

*** Variables ***
${CADDY_ADMIN}       http://localhost:2019
${CADDY_HTTP}        http://localhost:8088
${CADDY_HTTP_DNS}    http://localhost:8089
${CADDY_L4_HOST}     localhost
${CADDY_L4_TCP}      5432
${CADDY_L4_UDP}      9053
${CADDY_L4_SNI}      4443
${NGINX_IP}          172.28.0.10
${COREDNS_IP}        172.28.0.12
${STATUS_URL}        http://localhost:2019/netbird/status
${PING_URL}          http://localhost:2019/netbird/ping
${LOG_LEVEL_URL}     http://localhost:2019/netbird/log-level
${ROUTING_PEER}      integration-routing-peer-1
${EGRESS_HTTPS}      egress-https.test

*** Test Cases ***
Admin Status Shows All Nodes
    [Documentation]    Verify web, dns, and egress nodes are connected with management and signal
    ${resp}=    GET    url=${STATUS_URL}    params=format=json    expected_status=200
    ${nodes}=    Get From Dictionary    ${resp.json()}    nodes
    FOR    ${name}    IN    web    dns    egress
        Dictionary Should Contain Key    ${nodes}    ${name}
        ${node}=    Get From Dictionary    ${nodes}    ${name}
        ${mgmt}=    Get From Dictionary    ${node}    management
        Should Be True    ${mgmt}[connected]    ${name} management should be connected
        ${signal}=    Get From Dictionary    ${node}    signal
        Should Be True    ${signal}[connected]    ${name} signal should be connected
        ${local}=    Get From Dictionary    ${node}    local
        Should Not Be Empty    ${local}[ip]    ${name} local IP should be set
    END

Admin Status JSON Shows Routing Peer
    [Documentation]    Verify the routing peer appears in the peer list
    ${resp}=    GET    url=${STATUS_URL}    params=format=json    expected_status=200
    ${nodes}=    Get From Dictionary    ${resp.json()}    nodes
    ${node}=    Get From Dictionary    ${nodes}    web
    ${peers}=    Get From Dictionary    ${node}    peers
    ${peer_count}=    Get Length    ${peers}
    Should Be True    ${peer_count} >= 1    At least one peer should be visible

Admin Status Text Format
    [Documentation]    Verify the admin API returns human-readable text status
    ${resp}=    GET    url=${STATUS_URL}    expected_status=200
    Should Contain    ${resp.text}    web
    Should Contain    ${resp.text}    dns
    Should Contain    ${resp.text}    egress
    Should Contain    ${resp.text}    Management

Admin Set Log Level
    [Documentation]    Verify changing the NB log level at runtime
    ${body}=    Create Dictionary    level=debug
    ${resp}=    PUT    url=${LOG_LEVEL_URL}    json=${body}    expected_status=200
    # Restore to info
    ${body}=    Create Dictionary    level=info
    ${resp}=    PUT    url=${LOG_LEVEL_URL}    json=${body}    expected_status=200

Admin Ping TCP
    [Documentation]    Verify TCP ping through NetBird tunnel via admin API
    ${body}=    Create Dictionary    node=web    address=${NGINX_IP}:8080    network=tcp
    ${resp}=    POST    url=${PING_URL}    json=${body}    expected_status=200
    Should Be True    ${resp.json()}[reachable]    TCP ping should report reachable

Admin Ping UDP
    [Documentation]    Verify UDP ping through NetBird tunnel via admin API (dns node)
    ${body}=    Create Dictionary    node=dns    address=${COREDNS_IP}:53    network=udp
    ${resp}=    POST    url=${PING_URL}    json=${body}    expected_status=200
    Should Be True    ${resp.json()}[reachable]    UDP ping should report reachable

Admin Ping ICMP Via Web
    [Documentation]    Verify ICMP ping through NetBird tunnel via web node
    ${body}=    Create Dictionary    node=web    address=${NGINX_IP}    network=ping
    ${resp}=    POST    url=${PING_URL}    json=${body}    expected_status=200
    Should Be True    ${resp.json()}[reachable]    ICMP ping via web should report reachable

Admin Ping ICMP Via Dns
    [Documentation]    Verify ICMP ping through NetBird tunnel via dns node
    ${body}=    Create Dictionary    node=dns    address=${NGINX_IP}    network=ping
    ${resp}=    POST    url=${PING_URL}    json=${body}    expected_status=200
    Should Be True    ${resp.json()}[reachable]    ICMP ping via dns should report reachable

HTTP Reverse Proxy Returns Nginx JSON
    [Documentation]    HTTP request through Caddy reverse proxy via NetBird tunnel to nginx
    Wait Until Keyword Succeeds    30 sec    2 sec    Verify HTTP Proxy Response

HTTP Reverse Proxy Via Dns Node
    [Documentation]    HTTP request through Caddy reverse proxy via dns NetBird node to nginx
    Wait Until Keyword Succeeds    30 sec    2 sec    Verify HTTP Dns Proxy Response

HTTP Reverse Proxy Health Endpoint
    [Documentation]    Verify the nginx /health endpoint through the tunnel
    ${resp}=    GET    url=${CADDY_HTTP}/health    expected_status=200
    Should Contain    ${resp.text}    healthy

HTTP Reverse Proxy Multiple Requests
    [Documentation]    Verify multiple sequential requests work through the tunnel
    FOR    ${i}    IN RANGE    5
        ${resp}=    GET    url=${CADDY_HTTP}    expected_status=200
        Should Contain    ${resp.text}    nginx
    END

L4 TCP Proxy PostgreSQL Query
    [Documentation]    PostgreSQL query through Caddy L4 TCP proxy via NetBird tunnel
    Wait Until Keyword Succeeds    30 sec    2 sec    Verify PostgreSQL Connection

L4 TCP Proxy PostgreSQL Write And Read
    [Documentation]    Verify write and read through PostgreSQL via the tunnel
    ${result}=    Run Process    bash    -c
    ...    PGPASSWORD\=test psql -h ${CADDY_L4_HOST} -p ${CADDY_L4_TCP} -U test -d testdb -t -A -c "CREATE TABLE IF NOT EXISTS integration_test (id serial, name text); INSERT INTO integration_test (name) VALUES ('hello'); SELECT name FROM integration_test LIMIT 1;"
    Should Be Equal As Integers    ${result.rc}    0    psql write/read failed: ${result.stderr}
    Should Contain    ${result.stdout}    hello

L4 UDP Proxy DNS Query
    [Documentation]    DNS query through Caddy L4 UDP proxy via NetBird tunnel to CoreDNS
    Wait Until Keyword Succeeds    30 sec    2 sec    Verify DNS Query App

L4 UDP Proxy DNS Query Second Record
    [Documentation]    Verify a second DNS record resolves through the tunnel
    ${result}=    Run Process    bash    -c
    ...    dig @${CADDY_L4_HOST} -p ${CADDY_L4_UDP} db.test.local A +short
    Should Be Equal As Integers    ${result.rc}    0    dig command failed: ${result.stderr}
    Should Contain    ${result.stdout}    10.0.0.2

L4 SNI TLS Passthrough
    [Documentation]    TLS passthrough via SNI routing through NetBird tunnel to nginx HTTPS
    Wait Until Keyword Succeeds    60 sec    5 sec    Verify SNI TLS Passthrough

Egress L4 TCP Proxy
    [Documentation]    Routing peer connects to caddy's NB IP, caddy proxies to nginx on host
    Wait Until Keyword Succeeds    60 sec    5 sec    Verify Egress TCP Proxy

Egress SOCKS5 Proxy
    [Documentation]    Routing peer uses SOCKS5 through caddy's NB IP to reach nginx on host
    Wait Until Keyword Succeeds    60 sec    5 sec    Verify Egress SOCKS5 Proxy

Egress L4 UDP Proxy DNS
    [Documentation]    Routing peer queries DNS through caddy's NB UDP listener to CoreDNS
    Wait Until Keyword Succeeds    60 sec    5 sec    Verify Egress UDP Proxy

HTTPS On NetBird Bind Survives Reload
    [Documentation]    HTTPS site bound to the egress node serves HTTP/1.1 and HTTP/3,
    ...    also after a config reload. Runs last: the reload re-registers every node.
    Wait Until Keyword Succeeds    60 sec    5 sec    Verify Egress HTTPS
    Force Config Reload
    Wait Until Keyword Succeeds    90 sec    5 sec    Verify Egress HTTPS

*** Keywords ***
Wait For NetBird Connection
    [Documentation]    Wait until all NetBird nodes are connected to management and have peers
    Wait Until Keyword Succeeds    2 min    5 sec    All Nodes Connected

All Nodes Connected
    ${resp}=    GET    url=${STATUS_URL}    params=format=json    expected_status=200
    ${nodes}=    Get From Dictionary    ${resp.json()}    nodes
    FOR    ${name}    IN    web    dns    egress
        Dictionary Should Contain Key    ${nodes}    ${name}    Node ${name} not found in status
        ${node}=    Get From Dictionary    ${nodes}    ${name}
        ${mgmt}=    Get From Dictionary    ${node}    management
        Should Be True    ${mgmt}[connected]    ${name} management not connected
        ${peers}=    Get From Dictionary    ${node}    peers
        ${peer_count}=    Get Length    ${peers}
        Should Be True    ${peer_count} >= 1    ${name} has no peers connected yet
    END

Verify HTTP Proxy Response
    ${resp}=    GET    url=${CADDY_HTTP}    expected_status=200
    Should Contain    ${resp.text}    nginx

Verify HTTP Dns Proxy Response
    ${resp}=    GET    url=${CADDY_HTTP_DNS}    expected_status=200
    Should Contain    ${resp.text}    nginx

Verify PostgreSQL Connection
    ${result}=    Run Process    bash    -c
    ...    PGPASSWORD\=test psql -h ${CADDY_L4_HOST} -p ${CADDY_L4_TCP} -U test -d testdb -t -A -c "SELECT 1"
    Should Be Equal As Integers    ${result.rc}    0    psql command failed: ${result.stderr}
    Should Contain    ${result.stdout}    1

Verify DNS Query App
    ${result}=    Run Process    bash    -c
    ...    dig @${CADDY_L4_HOST} -p ${CADDY_L4_UDP} app.test.local A +short
    Should Be Equal As Integers    ${result.rc}    0    dig command failed: ${result.stderr}
    Should Contain    ${result.stdout}    10.0.0.1

Verify SNI TLS Passthrough
    ${result}=    Run Process    bash    -c
    ...    curl -sk --resolve echo-tls.test:${CADDY_L4_SNI}:127.0.0.1 https://echo-tls.test:${CADDY_L4_SNI}/
    Should Be Equal As Integers    ${result.rc}    0    curl command failed: ${result.stderr}
    Should Contain    ${result.stdout}    nginx-tls

Get Egress Node IP
    [Documentation]    Get the NetBird IP of the egress node from the admin status API
    ${resp}=    GET    url=${STATUS_URL}    params=format=json    expected_status=200
    ${nodes}=    Get From Dictionary    ${resp.json()}    nodes
    ${egress}=    Get From Dictionary    ${nodes}    egress
    ${local}=    Get From Dictionary    ${egress}    local
    ${ip_cidr}=    Set Variable    ${local}[ip]
    ${ip}=    Fetch From Left    ${ip_cidr}    /
    RETURN    ${ip}

Verify Egress TCP Proxy
    ${egress_ip}=    Get Egress Node IP
    ${result}=    Run Process    docker    exec    ${ROUTING_PEER}
    ...    curl    -sf    --connect-timeout    5    http://${egress_ip}:9080
    Should Be Equal As Integers    ${result.rc}    0    egress TCP proxy failed: ${result.stderr}
    Should Contain    ${result.stdout}    nginx

Verify Egress SOCKS5 Proxy
    ${egress_ip}=    Get Egress Node IP
    ${result}=    Run Process    docker    exec    ${ROUTING_PEER}
    ...    curl    -sf    --connect-timeout    5    --socks5    ${egress_ip}:1080    http://127.0.0.1:18080
    Should Be Equal As Integers    ${result.rc}    0    egress SOCKS5 proxy failed: ${result.stderr}
    Should Contain    ${result.stdout}    nginx

Verify Egress UDP Proxy
    ${egress_ip}=    Get Egress Node IP
    ${result}=    Run Process    docker    exec    ${ROUTING_PEER}
    ...    dig    @${egress_ip}    -p    9053    app.test.local    A    +short
    Should Be Equal As Integers    ${result.rc}    0    egress UDP DNS query failed: ${result.stderr}
    Should Contain    ${result.stdout}    10.0.0.1

Verify Egress HTTPS
    ${egress_ip}=    Get Egress Node IP
    ${result}=    Run Process    docker    exec    ${ROUTING_PEER}
    ...    curl    -sk    --connect-timeout    5    --resolve    ${EGRESS_HTTPS}:443:${egress_ip}    https://${EGRESS_HTTPS}/
    Should Be Equal As Integers    ${result.rc}    0    egress HTTPS failed: ${result.stderr}
    Should Contain    ${result.stdout}    egress-https HTTP/
    ${result}=    Run Process    docker    exec    ${ROUTING_PEER}
    ...    h3get    https://${EGRESS_HTTPS}/    ${egress_ip}:443
    Should Be Equal As Integers    ${result.rc}    0    egress HTTP/3 failed: ${result.stderr}
    Should Contain    ${result.stdout}    egress-https HTTP/3.0

Force Config Reload
    [Documentation]    Reload Caddy without changing the config: must-revalidate forces it.
    ...    Patches a field instead of posting the whole config, which holds the setup key.
    ${headers}=    Create Dictionary    Content-Type=application/json    Cache-Control=must-revalidate
    PATCH    url=${CADDY_ADMIN}/config/apps/netbird/log_level    data="info"    headers=${headers}    expected_status=200
