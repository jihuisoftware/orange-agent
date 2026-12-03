#!/usr/bin/env python3.12
"""Exercise bounded fixture-only reconciliation without changing the service's write retry rules."""
import tempfile
from pathlib import Path
from s3_fixture_seed import seed

def main():
    with tempfile.TemporaryDirectory() as tmp:
        root=Path(tmp);source=root/"source";got=root/"observed";source.write_bytes(b"local fixture")
        def exercise(answers,expected,writes):
            it=iter(answers);sent=[]
            def put():sent.append(1);return 28,0
            def get(path,limit):
                code,data=next(it)
                if data is not None:
                    assert limit==len(source.read_bytes());path.write_bytes(data)
                return code
            try:actual=seed(source,got,put,get,delay=lambda _:None)
            except RuntimeError as error:
                assert expected is not None and expected in str(error),(expected,error)
            else:assert expected is None and actual==writes
            assert len(sent)==writes
        data=source.read_bytes()
        exercise([((0,200),data)],None,1)
        exercise([((28,0),None),((0,200),data)],None,1)
        exercise([((22,404),None),((0,200),data)],None,2)
        exercise([((0,200),b"changed data")],"different bytes",1)
        exercise([((22,403),None)],"rejected",1)
        exercise([((28,0),None)]*4,"unavailable",1)
    print("PASS lost PUT reply, transient read, confirmed absence, mismatching bytes, denied read and bounded exhaustion")

if __name__=="__main__":main()
