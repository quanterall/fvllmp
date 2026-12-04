"""The token the test scripts send to pearl (pearl_erl/src/pearl_auth.erl).

PEARL_TOKEN when set (the dashboard container sets it for the suites it
runs), else PEARL_ADMIN_TOKEN from the repo's .env, for runs from a shell on
the host. No token at all still works while pearl's auth mode is warn.
"""
import os


def pearl_token():
    token = os.environ.get("PEARL_TOKEN")
    if token:
        return token
    env = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".env")
    try:
        with open(env) as f:
            for line in f:
                if line.startswith("PEARL_ADMIN_TOKEN="):
                    return line.split("=", 1)[1].strip() or None
    except OSError:
        pass
    return None


def pearl_headers():
    token = pearl_token()
    return {"Authorization": "Bearer " + token} if token else {}
