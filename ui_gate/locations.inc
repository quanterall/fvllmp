# Included by every gated server; the server sets $fvllmp_upstream.

# The password prompt. try_files runs after the access phase, so the cookie
# is set only once auth_basic has passed. (A `return` here would run before
# auth_basic and hand the cookie to anyone.)
location = /__fvllmp/login {
    auth_basic           "FVLLMP";
    auth_basic_user_file /etc/nginx/gate/htpasswd;
    try_files /__fvllmp_no_such_file @fvllmp_logged_in;
}
location @fvllmp_logged_in {
    add_header Set-Cookie "fvllmp_gate=$fvllmp_cookie_value; Path=/; HttpOnly; SameSite=Lax; Max-Age=2592000" always;
    return 302 /;
}

location = /__fvllmp/logout {
    add_header Set-Cookie "fvllmp_gate=; Path=/; HttpOnly; SameSite=Lax; Max-Age=0" always;
    default_type text/plain;
    return 200 "Logged out of the FVLLMP gate.\n";
}

# The gate itself (compose healthcheck).
location = /__fvllmp/ping {
    default_type text/plain;
    return 200 "ok\n";
}

# Up or down, for the dashboard's probes, without a login. nginx fetches the
# upstream's / itself (auth_request discards the body) and answers 204 when
# that got a 2xx, the same 401/403 when refused, and 500 when the service is
# down or failing, so no upstream content passes. The answer comes from
# try_files, after the access phase where auth_request runs (a `return`
# would skip it). The check inherits the server's proxy headers (7777 needs
# its own Host). A HEAD-based check hung: GET clients waited for a body.
# A service whose / redirects (LightRAG) reads as 500 here; the dashboard
# probes only the code graph.
location = /__fvllmp/up {
    auth_request /__fvllmp/up_check;
    try_files /__fvllmp_no_such_file @fvllmp_up;
}
location = /__fvllmp/up_check {
    internal;
    proxy_pass_request_body off;
    proxy_pass $fvllmp_upstream/;
}
location @fvllmp_up {
    return 204;
}

location / {
    if ($fvllmp_refuse = forbidden) {
        return 403 "This login does not open this port.\n";
    }
    if ($fvllmp_refuse = login) {
        return 302 /__fvllmp/login;
    }
    proxy_pass $fvllmp_upstream;
}
