"""Verify bytes when seeding private, unversioned test buckets, including a lost transport response."""
import hashlib
import time

def digest(path):
    sha=hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda:stream.read(1<<20),b""):sha.update(block)
    return sha.hexdigest()


def seed(source, observed, put, get, delay=time.sleep):
    """Callbacks return the numeric curl exit and HTTP status; they never log signed requests."""
    expected=digest(source);length=source.stat().st_size
    last_put=(0,0);last_get=(0,0);writes=0
    # Write once; reconcile ambiguity by reading the original key. Only a confirmed
    # absence permits another PUT. A conflicting committed version is never replaced.
    write=True
    for attempt in range(4):
        if write:
            last_put=put();writes+=1
            rc,status=last_put
            if status in (400,401,403) or rc==0 and status!=200 and status not in (408,429,500,502,503,504):
                raise RuntimeError(f"Private fixture PUT rejected (curl={rc}, http={status})")
        observed.unlink(missing_ok=True)
        last_get=get(observed,max(1,length))
        rc,status=last_get
        if rc==0 and status==200:
            if observed.stat().st_size!=length or digest(observed)!=expected:
                raise RuntimeError("Private fixture GET returned different bytes")
            return writes
        # curl --fail can reject a 404 before receiving its error body.
        write=rc in (0,22) and status==404
        if not write and (status in (400,401,403) or rc==63):
            raise RuntimeError(f"Private fixture content check rejected (curl={rc}, http={status})")
        if attempt<3:delay(.25*2**attempt)
    raise RuntimeError(f"Private fixture unavailable after reconciliation (PUT={last_put}, GET={last_get}, size={length})")
