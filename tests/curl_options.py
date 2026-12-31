# Copyright © 2026 Yuichiro Nakada / Project Berry Linux
# SPDX-License-Identifier: MPL-2.0
"""curl against servers of its own: digest, SOCKS, Unix sockets, --resolve, --next, etags, netrc, FTP ...
usage: curl_options.py CMDBOX   (or the real curl, to check the test)"""
import hashlib, http.server, os, socket, socketserver, subprocess, sys, tempfile, threading, time

prog = os.path.abspath(sys.argv[1])
real = os.path.basename(prog) == 'curl'
work = tempfile.TemporaryDirectory()
W = work.name
env = {k: v for k, v in os.environ.items() if 'proxy' not in k.lower()} | {'HOME': W, 'LC_ALL': 'C'}
seen = []


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def log_message(self, *a):
        pass

    def address_string(self):
        return 'x'

    def reply(self, code, body, **headers):
        self.send_response(code)
        for k, v in headers.items():
            self.send_header(k.replace('_', '-'), v)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        if self.command != 'HEAD':
            self.wfile.write(body)

    def do_GET(self):
        n = int(self.headers.get('Content-Length') or 0)
        body = self.rfile.read(n)
        seen.append((self.command, self.path, dict(self.headers), body))
        path = self.path.split('?')[0]
        if path.startswith('/digest'):
            alg = 'SHA-256' if '256' in path else 'MD5'
            h = lambda s: getattr(hashlib, 'sha256' if '256' in path else 'md5')(s.encode()).hexdigest()
            a = self.headers.get('Authorization', '')
            if a.startswith('Digest '):
                p = {k.strip(): v.strip(' "') for k, v in (x.split('=', 1) for x in a[7:].split(', '))}
                want = h(':'.join([h('me:realm x:secret'), 'abc', p['nc'], p['cnonce'], p['qop'], h(f'{self.command}:{self.path}')]))
                if p['response'] == want and p['uri'] == self.path and p['opaque'] == 'op':
                    return self.reply(200, b'welcome ' + body)
            return self.reply(401, b'no', WWW_Authenticate=f'Digest realm="realm x", qop="auth", nonce="abc", opaque="op", algorithm={alg}')
        if path == '/basic':
            ok = self.headers.get('Authorization') == 'Basic bWU6c2VjcmV0'
            return self.reply(200 if ok else 401, b'basic ok' if ok else b'no', **({} if ok else {'WWW_Authenticate': 'Basic realm="x"'}))
        if path == '/etag':
            same = self.headers.get('If-None-Match') == '"v1"'
            return self.reply(304 if same else 200, b'' if same else b'tagged', ETag='"v1"')
        if path == '/named':
            return self.reply(200, b'named', Content_Disposition='attachment; filename="given.txt"')
        if path == '/big':
            return self.reply(200, b'x' * 30000)
        if path == '/moved':
            return self.reply(302, b'', Location='/final')
        self.reply(200, f'{self.command} {self.path} {self.headers.get("Host")} {body.decode()}'.encode())
    do_POST = do_PUT = do_HEAD = do_GET


class Threads(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True


class UnixServer(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True

    def get_request(self):
        s, _ = super().get_request()
        return s, ('unix', 0)


def pump(a, b):
    def one(x, y):
        try:
            while d := x.recv(65536):
                y.sendall(d)
            y.shutdown(socket.SHUT_WR)
        except OSError:
            pass
    t = threading.Thread(target=one, args=(b, a), daemon=True); t.start(); one(a, b); t.join()


socks_log = []


class Socks(socketserver.BaseRequestHandler):
    def handle(self):
        s = self.request
        f = s.makefile('rb')
        v = f.read(1)[0]
        if v == 5:
            methods = f.read(f.read(1)[0])
            if 2 in methods and 0 not in methods or 2 in methods:
                s.sendall(b'\5\2'); f.read(1); user = f.read(f.read(1)[0]); password = f.read(f.read(1)[0])
                socks_log.append((user, password)); s.sendall(b'\1\0' if password == b'pw' else b'\1\1')
            else:
                s.sendall(b'\5\0')
            f.read(3)
            kind = f.read(1)[0]
            host = f.read(4) if kind == 1 else f.read(16) if kind == 4 else f.read(f.read(1)[0])
        else:
            f.read(1)
            port = f.read(2); host = f.read(4); kind = 1
            while f.read(1) != b'\0':
                pass
            if host[:3] == b'\0\0\0':
                host = b''
                while (ch := f.read(1)) != b'\0':
                    host += ch
                kind = 3
            socks_log.append((4, kind, host)); s.sendall(b'\0\x5a' + bytes(6))
        if v == 5:
            port = f.read(2); socks_log.append((5, kind, host)); s.sendall(b'\5\0\0\1' + bytes(6))
        t = socket.create_connection(('127.0.0.1', int.from_bytes(port, 'big')))
        pump(s, t)


ftp_log = []


class Ftp(socketserver.StreamRequestHandler):
    def handle(self):
        say = lambda t: self.wfile.write(t.encode() + b'\r\n')
        say('220 hello')
        data = None
        while line := self.rfile.readline().decode().strip():
            ftp_log.append(line)
            cmd = line.split()[0].upper()
            if cmd == 'USER': say('331 password')
            elif cmd == 'PASS': say('230 in')
            elif cmd == 'EPSV':
                data = socket.create_server(('127.0.0.1', 0)); say(f'229 ok (|||{data.getsockname()[1]}|)')
            elif cmd in ('STOR', 'APPE'):
                say('150 go'); c, _ = data.accept(); got = b''
                while d := c.recv(4096): got += d
                ftp_log.append(got); say('226 done')
            elif cmd == 'RETR':
                say('150 go'); c, _ = data.accept(); c.sendall(b'ftp file'); c.close(); say('226 done')
            elif cmd == 'SIZE': say('213 8')
            elif cmd == 'QUIT': say('221 bye'); return
            elif cmd == 'BAD': say('500 no')
            elif cmd == 'PWD': say('257 "/"')
            else: say('200 ok')


def serve(server):
    server.handle_error = lambda *a: None  # a client that hangs up
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


web = serve(Threads(('127.0.0.1', 0), Handler)); P = web.server_address[1]
unix = serve(UnixServer(W + '/sock', Handler))
socks = serve(type('S', (socketserver.ThreadingTCPServer,), {'daemon_threads': True})(('127.0.0.1', 0), Socks)); SP = socks.server_address[1]
ftp = serve(type('F', (socketserver.ThreadingTCPServer,), {'daemon_threads': True})(('127.0.0.1', 0), Ftp)); FP = ftp.server_address[1]
bad = total = 0


def curl(*args, stdin=b''):
    p = subprocess.run([prog] + ([] if real else ['curl']) + list(args), capture_output=True, env=env, cwd=W, timeout=20, input=stdin)
    return p.returncode, p.stdout.decode(errors='replace'), p.stderr.decode(errors='replace')


def check(name, got, want):
    global bad, total
    total += 1
    if got != want:
        bad += 1
        print(f'### {name}\n  want {want!r}\n  got  {got!r}')


U = f'http://127.0.0.1:{P}'
open(W + '/up', 'w').write('upload\n')
open(W + '/.netrc', 'w').write('machine other login a password b\nmachine 127.0.0.1\n  login me\n  password secret\n')
open(W + '/conf', 'w').write(f'# comment\nurl = "{U}/conf"\nsilent\n-H "X-One: 1"\ndata-raw = "a\\"b"\n')

check('digest md5', curl('-s', '--digest', '-u', 'me:secret', U + '/digest?a=1')[:2], (0, 'welcome '))
check('digest sha', curl('-s', '--digest', '-u', 'me:secret', U + '/digest256')[:2], (0, 'welcome '))
check('digest post', curl('-s', '--digest', '-u', 'me:secret', '-d', 'body', U + '/digest')[:2], (0, 'welcome body'))
check('digest wrong', curl('-s', '-f', '--digest', '-u', 'me:wrong', U + '/digest')[:2], (22, ''))
check('anyauth digest', curl('-s', '--anyauth', '-u', 'me:secret', U + '/digest')[:2], (0, 'welcome '))
check('anyauth basic', curl('-s', '--anyauth', '-u', 'me:secret', U + '/basic')[:2], (0, 'basic ok'))
check('netrc', curl('-s', '-n', U + '/basic')[:2], (0, 'basic ok'))
check('netrc-file', curl('-s', '--netrc-file', W + '/.netrc', U + '/basic')[:2], (0, 'basic ok'))
check('no netrc', curl('-s', U + '/basic')[:2], (0, 'no'))
check('unix socket', curl('-s', '--unix-socket', W + '/sock', 'http://some.host/x')[:2], (0, 'GET /x some.host '))
check('unix socket missing', curl('-s', '--unix-socket', W + '/none', 'http://some.host/x')[:2], (7, ''))
check('resolve', curl('-s', '--resolve', f'some.host:{P}:127.0.0.1', f'http://some.host:{P}/r')[:2], (0, f'GET /r some.host:{P} '))
check('connect-to', curl('-s', '--connect-to', f'some.host:80:127.0.0.1:{P}', 'http://some.host/c')[:2], (0, 'GET /c some.host '))
check('connect-to any', curl('-s', '--connect-to', f'::127.0.0.1:{P}', 'http://any.host/c')[:2], (0, 'GET /c any.host '))
check('socks5h', curl('-s', '--socks5-hostname', f'127.0.0.1:{SP}', f'http://far.host:{P}/s')[:2], (0, f'GET /s far.host:{P} '))
check('socks5h name', socks_log[-1], (5, 3, b'far.host'))
check('socks5', curl('-s', '--socks5', f'127.0.0.1:{SP}', U + '/s')[:2], (0, f'GET /s 127.0.0.1:{P} '))
check('socks5 name', socks_log[-1], (5, 1, b'\x7f\0\0\1'))
check('socks5 login', curl('-s', '-x', f'socks5h://us:pw@127.0.0.1:{SP}', f'http://far.host:{P}/s')[0], 0)
check('socks5 login sent', socks_log[-2], (b'us', b'pw'))
check('socks5 refused', curl('-s', '-x', f'socks5h://us:no@127.0.0.1:{SP}', f'http://far.host:{P}/s')[0], 97)
check('socks4a', curl('-s', '--socks4a', f'127.0.0.1:{SP}', f'http://far.host:{P}/s')[0], 0)
check('socks4a name', socks_log[-1], (4, 3, b'far.host'))
check('socks4', curl('-s', '--socks4', f'127.0.0.1:{SP}', U + '/s')[0], 0)
check('etag save', curl('-s', '--etag-save', 'tag', U + '/etag')[:2], (0, 'tagged'))
check('etag file', open(W + '/tag').read().strip(), '"v1"')
check('etag compare', curl('-s', '--etag-compare', 'tag', '-w', '%{http_code}', U + '/etag')[:2], (0, '304'))
check('next', curl('-s', '-d', 'x', U + '/1', '--next', '-s', U + '/2')[1], f'POST /1 127.0.0.1:{P} xGET /2 127.0.0.1:{P} ')
check('request-target', curl('-s', '--request-target', '*', '-X', 'OPTIONS', U + '/')[0], 0)
check('target sent', curl('-s', '--request-target', '/other', U + '/')[1], f'GET /other 127.0.0.1:{P} ')
t = time.monotonic(); r = curl('-s', '--limit-rate', '20k', '-o', 'big', U + '/big'); took = time.monotonic() - t
check('limit-rate', (r[0], os.path.getsize(W + '/big'), 0.8 < took < 5), (0, 30000, True))
check('host header', curl('-s', '-H', 'Host: mine', U + '/h')[1], 'GET /h mine ')
check('config', curl('-K', 'conf')[:2], (0, f'POST /conf 127.0.0.1:{P} a"b'))
check('config header', seen[-1][2].get('X-One'), '1')
check('-OJ', curl('-s', '-OJ', U + '/named')[0], 0)
check('-OJ file', open(W + '/given.txt').read(), 'named')
check('output-dir', curl('-s', '--create-dirs', '--output-dir', 'd/e', '-O', U + '/file')[0], 0)
check('output-dir file', os.path.exists(W + '/d/e/file'), True)
check('no-clobber', curl('-s', '--no-clobber', '-o', 'given.txt', U + '/n')[0], 0)
check('no-clobber files', (open(W + '/given.txt').read(), os.path.exists(W + '/given.txt.1')), ('named', True))
check('proto', curl('-s', '--proto', '=https', U + '/')[0], 1)
check('proto-redir', curl('-s', '-L', '--proto-redir', '=https', U + '/moved')[0], 1)
check('redirect', curl('-s', '-L', U + '/moved')[1], f'GET /final 127.0.0.1:{P} ')
check('proto-default', curl('-s', '--proto-default', 'http', f'127.0.0.1:{P}/d')[0], 0)
check('max-filesize', curl('-s', '--max-filesize', '1k', U + '/big')[0], 63)
check('bearer', (curl('-s', '--oauth2-bearer', 'T', U + '/')[0], seen[-1][2].get('Authorization')), (0, 'Bearer T'))
check('form-string', (curl('-s', '--form-string', 'a=@up', U + '/f')[0], b'@up' in seen[-1][3]), (0, True))
check('proxy', curl('-s', '-x', U, 'http://far.host/p')[1], 'GET http://far.host/p far.host ')
check('proxy header', (curl('-s', '-x', U, '--proxy-header', 'X-P: 1', 'http://far.host/p')[0], seen[-1][2].get('X-P')), (0, '1'))
check('rpm options', curl('--silent', '--show-error', '--fail', '--globoff', '--location', '-o', 'rpm.out', U + '/moved')[0], 0)
F = f'ftp://127.0.0.1:{FP}'
check('ftp get', curl('-s', F + '/a/b')[:2], (0, 'ftp file'))
check('ftp append', curl('-s', '-a', '-T', 'up', F + '/log')[0], 0)
time.sleep(0.1)
check('ftp append sent', (any(x == 'APPE log' for x in ftp_log), b'upload\n' in ftp_log), (True, True))
ftp_log.clear()
check('ftp quote', curl('-s', '-Q', 'NOOP', F + '/b')[0], 0)
check('ftp quote sent', 'NOOP' in ftp_log, True)
check('ftp quote fails', curl('-s', '-Q', 'BAD', F + '/b')[0], 21)
check('ftp quote may fail', curl('-s', '-Q', '*BAD', F + '/b')[0], 0)
check('unknown', curl('--bogus', U)[0], 2)
print(f'curl_options: {total - bad}/{total} agree')
sys.exit(bad > 0)
