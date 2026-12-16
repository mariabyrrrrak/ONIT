"""Bounded bad-login probe, run only inside the dedicated infra network container."""
import html
from http.cookiejar import CookieJar
import os
import re
import urllib.parse
import urllib.request

base = 'http://gitea:3000'
user = os.environ.get('LR3_TEST_USER', 'lr3-security-test')
opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(CookieJar()))
page = opener.open(base + '/user/login', timeout=5).read().decode()
match = re.search(r'name="_csrf"[^>]*value="([^"]+)"', page)
if not match:
    match = re.search(r'value="([^"]+)"[^>]*name="_csrf"', page)
if not match:
    raise SystemExit('CSRF token not found: stop, do not disable CSRF')
data = urllib.parse.urlencode({'_csrf': html.unescape(match[1]), 'user_name':user,
                              'password':'INTENTIONALLY-WRONG-LR3-PASSWORD'}).encode()
response = opener.open(urllib.request.Request(base + '/user/login', data=data), timeout=5)
# No cookie/token/password/form body printed. HTTP 200 alone does NOT prove authentication failed.
print('login_form_response=' + str(response.status) + '; verify new Failed authentication event in Gitea log')
