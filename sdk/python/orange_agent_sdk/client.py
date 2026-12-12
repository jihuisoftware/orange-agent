"""Fixed-origin, scoped personal automation reads. No browser session or mutation transport."""
import http.client
import json
import re
from typing import cast
from urllib.parse import urlencode, urlsplit

from .wire import WIRE, PersonalBudgetClosureView, PersonalBudgetList, ProviderIncomeList, WalletView

_LIMIT = 1024 * 1024
_ID = re.compile(r"[A-Za-z0-9_.:-]{1,128}", re.ASCII)
_TOKEN = re.compile(r"(?:oa1|oe1)\.[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\.[0-9a-f]{64}", re.ASCII)
_DECIMAL = re.compile(r"0|[1-9][0-9]{0,18}", re.ASCII)
_BASE = "/api/v1/automation/account/"

class InvalidResponse(ValueError):
    """The response was outside the published wire contract."""

class ApiFailure(Exception):
    def __init__(self, status: int, code: str, request_id: str):
        super().__init__(f"Orange Agent HTTP {status} ({code})")
        self.status, self.code, self.request_id = status, code, request_id

def _valid(kind, value):
    if kind.startswith("?"):
        return value is None or _valid(kind[1:],value)
    if kind.startswith("[]"):
        return isinstance(value,list) and len(value)<=100 and all(_valid(kind[2:],v) for v in value)
    if kind in WIRE:
        fields=WIRE[kind]
        return isinstance(value,dict) and value.keys()==fields.keys() and all(_valid(t,value[k]) for k,t in fields.items())
    if not isinstance(value,str):
        return False
    if kind=="id":
        return bool(_ID.fullmatch(value))
    if kind in ("money","count","timestamp"):
        return bool(_DECIMAL.fullmatch(value)) and (kind=="count" or int(value)<=2**63-1)
    if kind=="income_state":
        return value in ("pending","review","available")
    if kind=="status":
        return value in ("active","closing","closed")
    if kind=="reason":
        return value=="cancelled"
    return kind=="text"

def _object(pairs):
    out={}
    for name,value in pairs:
        if name in out:
            raise InvalidResponse("Duplicate JSON member")
        out[name]=value
    return out

class AccountClient:
    def __init__(self, origin: str, token: str, *, require_version: bool=False):
        if type(require_version) is not bool:
            raise ValueError("Expected a boolean version policy")
        self._require_version = require_version
        if not isinstance(token,str) or not _TOKEN.fullmatch(token):
            raise ValueError("Invalid personal automation credential")
        if not isinstance(origin,str) or any(ord(c)<=32 or c in "\\?#@" for c in origin):
            raise ValueError("Expected a service origin")
        uri=urlsplit(origin)
        if not uri.hostname or uri.path not in ("","/") or uri.scheme not in ("http","https"):
            raise ValueError("Expected an HTTP(S) origin")
        if uri.scheme=="http" and uri.hostname not in ("127.0.0.1","::1"):
            raise ValueError("Cleartext requires a loopback IP")
        self._host, self._port, self._tls, self._token = uri.hostname, uri.port, uri.scheme=="https", token

    def _get(self, path, schema):
        if self._token.startswith("oe1.") != (path.partition("?")[0]=="earnings"):
            raise ValueError("Wrong credential family for requested operation")
        cls=http.client.HTTPSConnection if self._tls else http.client.HTTPConnection
        conn=cls(self._host,self._port,timeout=15)
        try:
            conn.request("GET",_BASE+path,headers={"Authorization":"Bearer "+self._token,"Accept":"application/json","Orange-Account-Version":"1"})
            response=conn.getresponse()
            status=response.status
            if 300<=status<400:
                raise ApiFailure(status,"REDIRECT_REFUSED","")
            if status==200:
                versions=response.headers.get_all("Orange-Account-Version",[])
                if versions!=["1"] and (versions or self._require_version):
                    raise InvalidResponse("Unconfirmed account version")
            if response.getheader("Content-Type","").split(";")[0].strip().lower()!="application/json":
                raise InvalidResponse("Expected a JSON response")
            lengths=response.headers.get_all("Content-Length",[])
            if lengths and (len(lengths)!=1 or not re.fullmatch(r"[0-9]{1,19}",lengths[0]) or int(lengths[0])>_LIMIT or response.chunked):
                raise InvalidResponse("Invalid or oversized response length")
            body=response.read(_LIMIT+1)
            if lengths and int(lengths[0])!=len(body):
                raise InvalidResponse("Incomplete response")
            if len(body)>_LIMIT:
                raise InvalidResponse("Response exceeds size limit")
        finally:
            conn.close()
        try:
            value=json.loads(body.decode("utf-8"),object_pairs_hook=_object)
        except (UnicodeError,json.JSONDecodeError,RecursionError) as error:
            raise InvalidResponse("Malformed JSON") from error
        if not _valid(schema if status==200 else "ApiError",value):
            raise InvalidResponse("Response contract mismatch")
        if status!=200:
            code=value["code"]
            raise ApiFailure(status,code if re.fullmatch(r"[A-Z][A-Z0-9_]{0,95}",code) else "API_ERROR",value["request_id"])
        return value

    def wallet(self) -> WalletView:
        return cast(WalletView,self._get("wallet","WalletView"))

    @staticmethod
    def _page_query(after: str | None, limit: int) -> str:
        if type(limit) is not int or not 1<=limit<=100 or (after is not None and (not isinstance(after,str) or not _ID.fullmatch(after))):
            raise ValueError("Invalid account pagination")
        query={"limit":str(limit)}
        if after is not None:
            query["after"]=after
        return urlencode(query)

    def budgets(self, *, after: str | None=None, limit: int=50) -> PersonalBudgetList:
        page=cast(PersonalBudgetList,self._get("budgets?"+self._page_query(after,limit),"PersonalBudgetList"))
        if len(page["data"])>limit:
            raise InvalidResponse("Budget page exceeded its requested size")
        return page

    def earnings(self, *, after: str | None=None, limit: int=50) -> ProviderIncomeList:
        page=cast(ProviderIncomeList,self._get("earnings?"+self._page_query(after,limit),"ProviderIncomeList"))
        ids=[row["job_id"] for row in page["data"]]
        cursor=page["next_cursor"]
        if (len(ids)>limit or after in ids or len(set(ids))!=len(ids)
                or cursor is not None and (len(ids)!=limit or cursor!=ids[-1])):
            raise InvalidResponse("Invalid earnings page or continuation")
        return page

    def budget_closure(self, root: str) -> PersonalBudgetClosureView:
        if not isinstance(root,str) or not _ID.fullmatch(root) or root in (".",".."):
            raise ValueError("Invalid budget path component")
        view=cast(PersonalBudgetClosureView,self._get("budgets/"+root+"/closure","PersonalBudgetClosureView"))
        if view["budget"]["root_budget_id"]!=root:
            raise InvalidResponse("Returned a different budget")
        return view
