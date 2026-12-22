"""What VeloDive says and keeps after file commands, on throwaway folders (nothing on screen, no model). usage: check-files.py build/velodive-cli
Every case came out of the review of 22 Dec 2026. Old versions of its little text files end up in the Trash."""
import os,shutil,subprocess,sys,re
CLI=sys.argv[1]; B=os.path.expanduser("~/VeloBench/FileTest"); bad=0; n=0
def tree(d): return sorted(os.path.relpath(os.path.join(r,f),d) for r,_,fs in os.walk(d) for f in fs if f!=".DS_Store")
def case(name,files,lines,want=(),never=(),asked="",said=None,then=None,dirs=(),base=None):
    """want / never: texts that must / mustn't be in the output. then: file -> content afterwards."""
    global bad,n; n+=1; d=f"{base or B}/{n}"; shutil.rmtree(d,ignore_errors=True); os.makedirs(d)
    for x in dirs: os.makedirs(f"{d}/{x}")
    for f,c in files.items(): os.makedirs(os.path.dirname(f"{d}/{f}"),exist_ok=True); open(f"{d}/{f}","w").write(c)
    cmd=[CLI,"shell",*[l.replace("@",d) for l in lines],"--run"]+(["--asked",asked,"--said",said] if said is not None else [])
    o=subprocess.run(cmd,capture_output=True,text=True,timeout=60); out=o.stdout+o.stderr
    why=[f"missing: {w}" for w in want if w not in out]+[f"must not say: {w}" for w in never if w in out]
    for f,c in (then or {}).items():
        p=f"{d}/{f}"; now=open(p).read() if os.path.exists(p) else None
        if now!=c: why.append(f"{f} holds {now!r}, not {c!r}")
    bad+=bool(why); print(("BAD " if why else "ok  ")+name); 
    if why: print("     "+"\n     ".join(why)+"\n"+"\n".join("       | "+l for l in out.replace(d,"@").split("\n")))
E={}.fromkeys
desk={f"{x}":"x" for x in ("a.png","b.png","c.jpg","n.pdf","t.docx","song.mp3","podcast.m4a")}
sort=["mkdir -p @/Images @/Documents && mv @/a.png @/b.png @/c.jpg @/Images/ && mv @/n.pdf @/t.docx @/Documents/"]
case("the bug: two sounds left, done is held once, then said",desk,sort,["Still lying in","podcast.m4a, song.mp3","done -> HELD","done again -> accepted","Still in 1: podcast.m4a and song.mp3."],asked="Clean up this folder",said="Everything is sorted.")
case("the same, the model names them itself",desk,sort,["the person reads: Sorted; song.mp3 and podcast.m4a stay.\n"],asked="Clean up this folder",said="Sorted; song.mp3 and podcast.m4a stay.")
case("a small step after it doesn't hide them",desk|{},sort+["mkdir -p @/Old","rmdir @/Old"],["done -> HELD"],["Nothing is left"],asked="Clean up",said="Done.",)
case("nothing left",{"1.pdf":"","2.pdf":""},["mkdir -p @/P && mv @/1.pdf @/2.pdf @/P/"],["done -> accepted","the person reads: Moved both PDFs.\n"],["Still"],asked="Move the PDFs into P",said="Moved both PDFs.")
case("only the PDFs were asked for",{"1.pdf":"1","2.pdf":"2","p.jpg":"p"},["mkdir -p @/P && mv @/1.pdf @/2.pdf @/P/"],["now holds 1 file (p.jpg)","done -> accepted","the person reads: Moved the PDFs.\n"],asked="Move the PDFs into P",said="Moved the PDFs.")
case("one PDF missed",{"1.pdf":"1","2.pdf":"2","3.pdf":"3","p.jpg":"p"},["mkdir -p @/P && mv @/1.pdf @/2.pdf @/P/"],["done -> HELD","Still in 6: 3.pdf."],["p.jpg."],asked="Move the PDFs into P",said="Moved the PDFs.")
case("files picked by name",{"March report.txt":"","April report.txt":"","May report.txt":""},["mkdir -p @/Q && mv '@/March report.txt' '@/April report.txt' @/Q/"],["done -> accepted"],["Still"],asked="Move the March and April reports to Q",said="Moved them.")
case("one file out of many",{"In/a.wav":"a","In/b.wav":"b","In/c.wav":"c"},["mkdir -p @/Out && mv @/In/a.wav @/Out/"],["now holds 2 files","done -> accepted"],["Nothing"],asked="Move a.wav to Out",said="Moved it.")
case("a failed move, then a look",{"In/b.wav":"b","In/c.wav":"c"},["mkdir -p @/Out && mv @/In/b.wav @/Out/","mv @/In/c.wav @/Nowhere/x/","ls @/In"],["done -> HELD","This step failed","One step didn't work"],asked="Move b and c to Out",said="Moved both.")
case("a failed move put right",{"In/b.wav":"b","In/c.wav":"c"},["mkdir -p @/Out && mv @/In/b.wav @/Out/","mv @/In/c.wav @/Nowhere/x/","mv @/In/c.wav @/Out/"],["done -> accepted"],["didn't work"],asked="Move b and c to Out",said="Moved both.")
case("a name that is there already is skipped",{"A/y.txt":"1","B/y.txt":"2"},["mkdir -p @/D && mv @/A/y.txt @/B/y.txt @/D/"],["stopped with an error"],["Nothing is left in “B”"],then={"B/y.txt":"2","D/y.txt":"1"},asked="Put both in D",said="Done.")
case("packages count as files",{"a.wav":"a","b.wav":"b","Song.band/x":"x","Notes.rtfd/x":"x"},["mkdir -p @/S && mv @/a.wav @/b.wav @/S/"],["Song.band"],["Nothing is left"])
case("a folder moved with what is in it",{"Invoices/1.pdf":"1","Invoices/2.pdf":"2"},["mkdir -p @/Archive && mv @/Invoices @/Archive/"],["1 item moved into “Archive”"],["deleted","1.pdf”","no longer there"],then={"Archive/Invoices/1.pdf":"1"})
case("the same next to a delete",{"Taxes/t.pdf":"1"},["mkdir -p @/Archive @/Old","mv @/Taxes @/Archive/ && rmdir @/Old"],["deleted for good: “Old”"],["t.pdf"])
case("> over a file",{"list.txt":"my important list"},["echo hello > @/list.txt"],["replaced: “list.txt”","in the Trash"],then={"list.txt":"hello\n"})
case(">> only adds",{"list.txt":"one\n"},["echo two >> @/list.txt"],["text added to: “list.txt”"],["Trash"],then={"list.txt":"one\ntwo\n"})
case("reading and writing one file is refused",{"a.txt":"AAA","b.txt":"BBB"},["cat @/a.txt @/b.txt > @/b.txt","cat @/a.txt @/b.txt >> @/a.txt","sort < @/a.txt > @/a.txt","cat @/A.txt | sort > @/a.txt","cat @/*.txt > @/b.txt"],["-> refused"],["exit 0"],then={"a.txt":"AAA","b.txt":"BBB"})
case("a folder isn't copied into itself",{"A/x":"x","A/B/y":"y"},["cp -R @/A @/A/B/","ditto @/A @/A/New","cp -R @/A/ @/a/New/Deep"],["-> refused"],["exit 0"],then={"A/B/y":"y"})
case("joining files is fine",{"a.txt":"AAA","b.txt":"BBB"},["cat @/a.txt @/b.txt > @/c.txt && cp -R @/ /tmp/vf/copy && grep A @/a.txt > @/d.txt"],["exit 0"],["refused"],then={"c.txt":"AAABBB"},base="/tmp/vf")
case("ditto over a file",{"new.txt":"new","notes.txt":"old notes"},["ditto @/new.txt @/notes.txt"],["replaced: “notes.txt”","in the Trash"],then={"notes.txt":"new"})
case("textutil over a file",{"memo.txt":"old memo"},["echo hi > @/x.txt && textutil -convert rtf @/x.txt -output @/memo.rtf && textutil -convert txt @/memo.rtf"],["memo.txt","in the Trash"])
case("cp -Rf over an edited folder",{"Src/Photos/p.txt":"old","Dst/Photos/p.txt":"edited by me"},["cp -Rf @/Src/Photos @/Dst/"],["p.txt","in the Trash"],then={"Dst/Photos/p.txt":"old"})
case("mv -f over a file",{"in/x.txt":"new","x.txt":"old"},["mv -f @/in/x.txt @/x.txt"],["replaced: “x.txt”","in the Trash"],["no longer there"],then={"x.txt":"new"})
case("two files of one name in one line",{"A/x.txt":"from A","B/x.txt":"from B"},["mkdir -p @/D && mv -f @/A/x.txt @/B/x.txt @/D/"],["VeloDive put it in the Trash"],then={"D/x.txt":"from B"})
case("the same, copied then deleted",{"A/i.jpg":"from A","B/i.jpg":"from B"},["mkdir -p @/D && cp -f @/A/i.jpg @/B/i.jpg @/D/ && rm @/A/i.jpg @/B/i.jpg"],["VeloDive put it in the Trash"],then={"D/i.jpg":"from B"})
case("another file of that name copied, then the first deleted",{"A/notes.txt":"A's words","C/notes.txt":"C's words"},["mkdir -p @/B && cp @/C/notes.txt @/B/ && rm @/A/notes.txt"],["VeloDive put it in the Trash"],["1 item moved"])
case("copied and then deleted is a move",{"A/n.txt":"words"},["mkdir -p @/B && cp @/A/n.txt @/B/ && rm @/A/n.txt"],["1 item moved into “B”"],["Trash"],then={"B/n.txt":"words"})
case("keep the old version, put the new one in",{"plan.txt":"v1","New/plan.txt":"v2","Old/z":""},["mv @/plan.txt @/Old/ && mv -f @/New/plan.txt @/plan.txt"],["exit 0"],["Trash"],then={"plan.txt":"v2","Old/plan.txt":"v1"})
case("a line that fails first leaves the file alone",{"a.txt":"new","b.txt":"old"},["mv @/none.txt @/c.txt && mv -f @/a.txt @/b.txt"],[],["replaced","Trash"],then={"a.txt":"new","b.txt":"old"})
case("a delete that was asked for",{"junk.tmp":"j"},["rm @/junk.tmp"],["deleted for good: “junk.tmp”"],["in the Trash, so"])
case("80 files in one line",{f"m/{i}.txt":str(i) for i in range(80)},["mkdir -p @/n && mv "+" ".join(f"@/m/{i}.txt" for i in range(75))+" @/n/"],["75 items moved into “n”"],["no longer there","deleted"],base="/tmp/vf")
case("a folder emptied, then removed",{"Sub/x.png":"x","Sub/y.pdf":"y","Sub/z.txt":"z"},["mkdir -p @/O && mv @/Sub/x.png @/Sub/y.pdf @/O/","mv @/Sub/z.txt @/O/ && rmdir @/Sub"],["done -> accepted"],["didn't work"],asked="Empty Sub into O",said="Done.")
case("a lost ending",{"r.txt":"r"},["mv @/r.txt @/final-report"],["no longer ends in .txt"])
case("endings that are the same",{"I.jpeg":"i","p.htm":"p","Shot at 10.32.15":"s"},["mv @/I.jpeg @/I.jpg","mv @/p.htm @/p.html","mv '@/Shot at 10.32.15' '@/Login page'"],[],["no longer ends"])
case("only the capitals change",{"report.txt":"r"},["mv -f @/report.txt @/Report.txt"],["renamed"],["Trash","replaced"])
case("sorted again out of a folder it filled",{f"{i}.png":str(i) for i in range(5)},["mkdir -p @/Images @/Shots && mv @/0.png @/1.png @/2.png @/3.png @/4.png @/Images/","mv @/Images/0.png @/Images/1.png @/Images/2.png @/Shots/"],["done -> accepted"],["Still in"],asked="Sort my pictures",said="Sorted.")
case("names with spaces, quotes, emoji",{"it's é 😀.pdf":"1","b [x].pdf":"2"},["mkdir -p @/P && mv \"@/it's é 😀.pdf\" '@/b [x].pdf' @/P/"],["2 items moved into “P”","now holds 1 folder (P)"],then={"P/it's é 😀.pdf":"1"})
case("cp with a slash copies what is in the folder",{"New/2026/r.txt":"empty","New/t.txt":"n","Old/2026/r.txt":"my report","Old/t.txt":"o"},["cp -Rf @/New/ @/Old/"],["r.txt","t.txt","in the Trash"],["lost","nothing"],then={"Old/2026/r.txt":"empty"})
case("hidden files left in a folder that is deleted",{"A/a.txt":"a","A/.notes":"hidden","B/z":"z"},["mv @/A/* @/B/ && rm -r @/A"],["“.notes” (VeloDive put it in the Trash"])
case("a folder moved, then written into",{"Projects/x.txt":"mine","Projects/Deep/y.txt":"mine too","Updates/Projects/x.txt":"other","Updates/Projects/Deep/y.txt":"other y","Archive/z":""},["mv @/Projects @/Archive/ && cp -Rf @/Updates/Projects @/Archive/"],["x.txt","y.txt","in the Trash"])
case("a folder renamed, then written into",{"Notes/todo.txt":"my long list","todo.txt":"short"},["mv @/Notes @/Notes2026 && mv -f @/todo.txt @/Notes2026/"],["todo.txt","in the Trash"],then={"Notes2026/todo.txt":"short"})
case("a whole folder copied, then deleted, is a move",{"Photos/a.jpg":"a","Photos/s/b.jpg":"b","Backup/z":""},["cp -R @/Photos @/Backup/ && rm -r @/Photos"],["1 item moved into “Backup”"],["Trash","deleted"],then={"Backup/Photos/s/b.jpg":"b"})
case("the same into a folder of that name",{"Photos/new.jpg":"new","Backup/Photos/old.jpg":"old"},["cp -R @/Photos @/Backup/ && rm -r @/Photos"],[],["Trash"],then={"Backup/Photos/new.jpg":"new","Backup/Photos/old.jpg":"old"})
case("capitals differ",{"Report.txt":"new","D/report.txt":"old"},["mv -f @/Report.txt @/D/"],["in the Trash"],["lost"])
case("adding to a zip",{"P/a.jpg":"a","M/b.jpg":"b"},["zip -r @/Album @/P","zip -r @/Album @/M"],["Album.zip"],["lost"])
case("a link pointed elsewhere",{"1.txt":"1","2.txt":"2"},["ln -s @/1.txt @/l","ln -sf @/2.txt @/l"],[],["couldn't keep"])
case("screenshots picked by their name",{"Screenshot 1.png":"1","Screenshot 2.png":"2","Screenshot 3.png":"3","beach.png":"b","cat.png":"c"},["mkdir -p @/Screenshots && mv @/Screenshot*.png @/Screenshots/"],["done -> accepted"],["Still in"],asked="Put my screenshots in a folder called Screenshots",said="They are in Screenshots.")
case("a second backup",{"a.txt":"a","b.txt":"b","B/a.txt":"a"},["cp @/a.txt @/b.txt @/B/"],["done -> accepted"],["didn't work"],asked="Back up a and b into B",said="Done.")
mix={f"{x}":x for x in ("a.png","b.jpg","n.pdf","t.docx","u.txt","Zed.dmg","old.zip","trip.mov","song.mp3")}
put=["mkdir -p @/Images @/Documents && mv @/a.png @/b.jpg @/Images/ && mv @/n.pdf @/t.docx @/u.txt @/Documents/"]
case("two kinds asked for, five kinds there",mix,put,["done -> accepted","now holds 4 files"],["Still"],asked="Put the pictures into a folder Images and the documents into a folder Documents",said="Done.")
case("the same, one document missed",mix|{"v.txt":"v"},put,["done -> HELD","v.txt.\n"],["song.mp3.\n","loose there: Zed"],asked="Put the pictures into a folder Images and the documents into a folder Documents",said="Done.")
case("the same words with everything",mix,put,["done -> HELD","song.mp3"],asked="Clean this up: the pictures into Images, the documents into Documents, and everything else by kind",said="Done.")
case("some kinds are to be left",{"a.png":"1","b.jpg":"2","s.mp3":"3","t.wav":"4","lease.pdf":"5","tax.pdf":"6"},["mkdir -p @/Pictures @/Sounds && mv @/a.png @/b.jpg @/Pictures/ && mv @/s.mp3 @/t.wav @/Sounds/"],["done -> accepted"],["Still"],asked="Sort this folder but leave the PDFs where they are",said="Pictures and sounds are sorted.")
case("invoices picked by name",{"invoice-1.pdf":"1","invoice-2.pdf":"2","invoice-3.pdf":"3","resume.pdf":"r"},["mkdir -p @/Invoices && mv @/invoice-*.pdf @/Invoices/"],["done -> accepted"],["Still in"],asked="Move my invoices into a folder",said="Your 3 invoices are in Invoices.")
case("a clean-up that says what stays",desk,sort,["the person reads: Sorted; the sounds stay for now.\n"],asked="Tidy up this folder",said="Sorted; the sounds stay for now.")
import time
for how,most in (("cp @/A/* @/B/ && rm @/A/*",3.5),("cp -R @/A @/B/ && rm -r @/A",3.5),("mv @/A/* @/B/",1.5)):
    t=time.time(); case("2900 files: "+how,{f"A/{i}.txt":str(i%7) for i in range(2900)}|{"B/z":""},[how],["moved into"],["Trash","deleted"]); s=time.time()-t; print(f"     {s:.1f} s with making them"); bad+=s>most+1
print(f"{n} cases, {bad} bad"); shutil.rmtree(B); shutil.rmtree("/tmp/vf",ignore_errors=True); sys.exit(bad>0)
