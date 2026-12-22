"""How replies are read aloud: numbers, dates, addresses, lists (text only, no sound). usage: check-spoken.py velodive-cli [--show file]
Every case came out of the reviews of 22 and 23 Dec 2026. " | " marks where the voice pauses between pieces."""
import subprocess,sys,os
def spoken(lines):
    o=subprocess.run([sys.argv[1],"spoken",*lines],capture_output=True,text=True,timeout=60).stdout; out=[]
    for l in lines:
        head=l+"\n  -> "; assert o.startswith(head),(l,o[:200]); o=o[len(head):]
        said,_,o=o.partition("\n     "); pieces,_,o=o.partition("\n"); out.append(pieces)
    return out
if "--show" in sys.argv:
    L=[l for l in open(sys.argv[-1]).read().split("\n") if l]
    for a,b in zip(L,spoken(L)): print(a+"\n    "+b)
    sys.exit()
rows=[r.split("\n    ") for r in open(os.path.join(os.path.dirname(os.path.abspath(__file__)),"spoken-cases.txt")).read().strip().split("\n\n")]
ins=[a.replace("\\n","\n") for a,_ in rows]; bad=0
for (a,want),got in zip(rows,spoken(ins)):
    if got!=want: bad+=1; print(f"BAD {a}\n  want {want}\n  got  {got}")
print(f"{len(rows)-bad} of {len(rows)} right"); sys.exit(bad>0)
