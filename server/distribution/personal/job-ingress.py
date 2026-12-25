#!/usr/bin/env python3
"""Foreground-only loopback TLS entry for the personal desktop development package."""
import argparse
from contextlib import contextmanager
import os
from pathlib import Path
import signal
import socket
import ssl
import stat
import subprocess
import tempfile
import time

PORT=43122
BINARY="/usr/sbin/httpd"


def settings(tls, upstream):
    if not 1024<=upstream<=65535 or upstream==PORT:
        raise ValueError("Use a separate unprivileged loopback User API port")
    if tls.is_symlink() or not tls.is_dir():
        raise ValueError("A private TLS directory is required")
    folder=tls.resolve(strict=True)
    if folder.stat().st_uid!=os.geteuid() or folder.stat().st_mode&0o077:
        raise ValueError("Use a 0700 TLS directory owned by the current user")
    cert=folder/"cert.pem"
    key=folder/"key.pem"
    for file in (key,cert):
        st=file.lstat()
        if not stat.S_ISREG(st.st_mode) or st.st_nlink!=1 or st.st_uid!=os.geteuid() or st.st_size>65536:
            raise ValueError("Only private regular files are allowed")
        if file==key and st.st_mode&0o077:
            raise ValueError("Use a private server key")
        if any(c in str(file) for c in ('"',"\\","$","\r","\n")) or not str(file).isprintable():
            raise ValueError("Invalid TLS directory path")
    ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER).load_cert_chain(cert,key)
    built=subprocess.check_output([BINARY,"-l"],text=True)
    modules=[]
    for module in ("mpm_event","unixd","authz_core","ssl","proxy","proxy_http","rewrite","headers"):
        if "mod_"+module+".c" in built or module=="unixd" and "unixd.c" in built:continue
        modules.append(f'LoadModule {module}_module "/usr/libexec/apache2/mod_{module}.so"')
    allow=(r"^/api/v1/(?:auth/(?:desktop-(?:job|supply|supply-control|supply-interrupt|supply-settings|supply-statement|supply-sharing|delivery-review|text-order|text-result|text-cancel|text-stream|media|test-checkout|test-refund|wallet-activity)|callback)|automation/(?:(?:job|supply|supply-control|supply-interrupt|supply-settings|supply-statement|supply-sharing|delivery-review|text-order|text-result|text-cancel|text-stream|media|test-checkout|test-refund|wallet-activity)-pairing|delivery-reviews|wallet-activity|test-refunds/[a-f0-9-]{36}|media(?:/uploads/[a-f0-9-]{36}(?:/[a-f0-9-]{36})?)?|test-checkout/(?:catalog|return|redeem|orders(?:/[a-f0-9-]{36}(?:/(?:session|cancel|reconcile))?)?)|text-cancel/orders/[a-zA-Z0-9_.:-]{1,128}/jobs/[a-zA-Z0-9_.:-]{1,128}(?:/cancel)?|text-stream/orders/[a-zA-Z0-9_.:-]{1,128}/jobs/[a-zA-Z0-9_.:-]{1,128}(?:/committed)?|text-result/orders/[a-zA-Z0-9_.:-]{1,128}/jobs/[a-zA-Z0-9_.:-]{1,128}|text-order/(?:first-budget|budgets|models|capacity|sharing|review|submit|(?:assessment|orders)/[a-zA-Z0-9_.:-]{1,128})|supply-statement|supply(?:/[a-zA-Z0-9_.:-]{1,128}(?:/(?:rates|settings))?)?|job-recovery"
           r"(?:/owners/[a-zA-Z0-9_.:-]{1,128}/jobs/[a-zA-Z0-9_.:-]{1,128})?"
           r"|account/(?:wallet|earnings|budgets(?:/[a-zA-Z0-9_.:-]{1,128}/closure)?)))$")
    return "\n".join([*modules,
        "ServerName 127.0.0.1","PidFile personal.pid","ErrorLog personal-error.log",
        "DefaultRuntimeDir .","Mutex file:. default","LogLevel warn","Timeout 25",
        "ServerLimit 1","StartServers 1","ThreadsPerChild 12","MaxRequestWorkers 12",
        "MinSpareThreads 1","MaxSpareThreads 13","ProxyRequests Off","TraceEnable Off",
        "ServerTokens Prod","ServerSignature Off","<Directory />","Require all denied","</Directory>",
        f"Listen 127.0.0.1:{PORT}",f"<VirtualHost 127.0.0.1:{PORT}>",
        f"ServerName 127.0.0.1:{PORT}","SSLEngine on","SSLProtocol all -SSLv3 -TLSv1 -TLSv1.1",
        f'SSLCertificateFile "{cert}"',f'SSLCertificateKeyFile "{key}"',
        "ProxyPreserveHost Off","ProxyErrorOverride Off","ProxyAddHeaders Off","LimitRequestBody 4096",
        "RewriteEngine On",r"RewriteCond %{HTTP_HOST} !^127\.0\.0\.1:43122$",
        "RewriteRule ^ - [R=421,L]",f"RewriteCond %{{REQUEST_URI}} !{allow}",
        "RewriteCond %{REQUEST_URI} !^/network/v1/(?:supply|offers/(?:status|search|match|check|review))$",
        "RewriteRule ^ - [R=404,L]",
        "RewriteCond %{REQUEST_URI} ^/network/v1/supply$",
        "RewriteCond %{REQUEST_METHOD} !^(?:GET|POST)$","RewriteRule ^ - [R=405,L]",
        "RewriteCond %{REQUEST_URI} !^/network/v1/(?:supply|offers/(?:search|match|check|review))$",
        "RewriteCond %{REQUEST_URI} !^/api/v1/automation/(?:job|supply|supply-control|supply-interrupt|supply-settings|supply-statement|supply-sharing|delivery-review|text-order|text-result|text-cancel|text-stream|media|test-checkout|test-refund|wallet-activity)-pairing$",
        "RewriteCond %{REQUEST_URI} !^/api/v1/automation/supply/[^/]+(?:/settings)?$",
        "RewriteCond %{REQUEST_URI} !^/api/v1/automation/(?:delivery-reviews|test-refunds/[a-f0-9-]{36}|text-order/(?:first-budget|review|submit|assessment/[a-zA-Z0-9_.:-]{1,128})|text-cancel/orders/[a-zA-Z0-9_.:-]{1,128}/jobs/[a-zA-Z0-9_.:-]{1,128}/cancel)$",
        "RewriteCond %{REQUEST_URI} !^/api/v1/automation/test-checkout/(?:redeem|orders(?:/[a-f0-9-]{36}/(?:session|cancel|reconcile))?)$",
        "RewriteCond %{REQUEST_URI} !^/api/v1/automation/media/uploads/[a-f0-9-]{36}(?:/[a-f0-9-]{36})?$",
        "RewriteCond %{REQUEST_METHOD} !^GET$","RewriteRule ^ - [R=405,L]",
        "RewriteCond %{REQUEST_URI} ^/api/v1/automation/test-checkout/(?:redeem|orders(?:/[a-f0-9-]{36}/(?:session|cancel|reconcile))?)$",
        "RewriteCond %{REQUEST_METHOD} !^POST$","RewriteRule ^ - [R=405,L]",
        "RewriteCond %{REQUEST_URI} ^/api/v1/automation/(?:delivery-reviews|test-refunds/[a-f0-9-]{36}|text-order/assessment/[a-zA-Z0-9_.:-]{1,128})$",
        "RewriteCond %{REQUEST_METHOD} !^(?:GET|POST)$","RewriteRule ^ - [R=405,L]",
        "RewriteCond %{REQUEST_URI} ^/api/v1/automation/(?:text-order/(?:first-budget|review|submit)|text-cancel/orders/[a-zA-Z0-9_.:-]{1,128}/jobs/[a-zA-Z0-9_.:-]{1,128}/cancel)$",
        "RewriteCond %{REQUEST_METHOD} !^POST$","RewriteRule ^ - [R=405,L]",
        "RewriteCond %{REQUEST_URI} ^/network/v1/offers/(?:search|match|check|review)$",
        "RewriteCond %{REQUEST_METHOD} !^POST$","RewriteRule ^ - [R=405,L]",
        '<LocationMatch "^/network/v1/offers/review$">',"LimitRequestBody 307200","</LocationMatch>",
        '<LocationMatch "^/api/v1/automation/text-order/review$">',"LimitRequestBody 307200","</LocationMatch>",
        "RewriteCond %{REQUEST_URI} ^/api/v1/automation/supply/[^/]+(?:/settings)?$",
        "RewriteCond %{REQUEST_METHOD} !^PUT$","RewriteRule ^ - [R=405,L]",
        "RewriteCond %{REQUEST_URI} ^/api/v1/automation/(?:job|supply|supply-control|supply-interrupt|supply-settings|supply-statement|supply-sharing|delivery-review|text-order|text-result|text-cancel|text-stream|media|test-checkout|test-refund|wallet-activity)-pairing$",
        "RewriteCond %{REQUEST_METHOD} !^(?:POST|DELETE)$","RewriteRule ^ - [R=405,L]",
        "RewriteCond %{REQUEST_URI} ^/api/v1/automation/media/uploads/[a-f0-9-]{36}$",
        "RewriteCond %{REQUEST_METHOD} !^(?:GET|PUT)$","RewriteRule ^ - [R=405,L]",
        "RewriteCond %{REQUEST_URI} ^/api/v1/automation/media/uploads/[a-f0-9-]{36}/[a-f0-9-]{36}$",
        "RewriteCond %{REQUEST_METHOD} !^(?:GET|DELETE)$","RewriteRule ^ - [R=405,L]",
        # Reject oversized TXT before proxying. A 413 from the upstream while
        # Apache is still forwarding a body can otherwise become a 502.
        "RewriteCond %{REQUEST_URI} ^/api/v1/automation/media/uploads/[a-f0-9-]{36}$",
        "RewriteCond %{REQUEST_METHOD} ^PUT$",
        "RewriteCond %{HTTP:Content-Type} ^text/plain$",
        "RewriteCond %{HTTP:Content-Length} -gt65536",
        "RewriteRule ^ - [R=413,L]",
        '<LocationMatch "^/api/v1/automation/media/uploads/[a-f0-9-]{36}$">',"LimitRequestBody 16777216","</LocationMatch>",
        "RequestHeader unset Proxy","RequestHeader unset Forwarded","RequestHeader unset X-Forwarded-Host",
        "RequestHeader unset X-Forwarded-For","RequestHeader unset X-Forwarded-Proto",
        '<Location "/api/v1/auth/">',"RequestHeader unset Authorization",
        'RequestHeader edit* Cookie "(^|;)(?![[:blank:]]*__Host-orange-user-flow=)[^;]+" ""',
        'RequestHeader edit Cookie "^[;[:blank:]]+" ""',"</Location>",
        "Header always set Referrer-Policy no-referrer","Header always set Cache-Control no-store",
        f"ProxyPass /network/v1/supply http://127.0.0.1:{upstream}/network/v1/supply",
        f"ProxyPass /network/v1/offers/ http://127.0.0.1:{upstream}/network/v1/offers/",
        f"ProxyPass /api/v1/ http://127.0.0.1:{upstream}/api/v1/","</VirtualHost>",""])


@contextmanager
def running(tls,upstream):
    if os.geteuid()==0:raise ValueError("Run as a normal user")
    with tempfile.TemporaryDirectory(prefix="orange-private-job-ingress-") as tmp:
        root=Path(tmp).resolve()
        config=root/"httpd.conf"
        config.write_text(settings(tls,upstream))
        cmd=[BINARY,"-d",str(root),"-f",str(config)]
        subprocess.run([*cmd,"-t"],check=True,timeout=12)
        with subprocess.Popen([*cmd,"-DFOREGROUND"],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL) as child:
            try:
                end=time.monotonic()+12
                while True:
                    if child.poll() is not None:raise RuntimeError("Private TLS listener failed")
                    try:
                        with socket.create_connection(("127.0.0.1",PORT),timeout=.2):break
                    except OSError:
                        if time.monotonic()>end:raise TimeoutError("Private listener not ready")
                        time.sleep(.1)
                yield child
            finally:
                if child.poll() is None:
                    child.terminate()
                    try:child.wait(timeout=15)
                    except subprocess.TimeoutExpired:
                        child.kill();child.wait(timeout=6);raise


def main():
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--tls",type=Path,required=True)
    cli.add_argument("--api-port",type=int,default=43123)
    args=cli.parse_args()
    def stop(*_):
        raise KeyboardInterrupt
    signal.signal(signal.SIGTERM,stop)
    try:
        with running(args.tls,args.api_port) as process:
            print("Personal desktop HTTPS listener https://127.0.0.1:43122",flush=True)
            raise SystemExit(process.wait())
    except KeyboardInterrupt:
        return


if __name__=="__main__":main()
