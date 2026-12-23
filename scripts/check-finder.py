"""Finding, choosing and reading files, on a made-up home folder: no AI model, nothing opened, none of your files.
usage: check-finder.py velodive-cli. Cases: finding by any part, close names, time, kind, follow-ups, clicks; the
"pay" question; which file is clearly the one (months in names, parts of words, the newest, folders nearly called that);
every line of file-word-cases.tsv."""
import json,os,subprocess,sys,tempfile,time,shutil
cli,here=sys.argv[1],os.path.dirname(os.path.abspath(__file__)); bad=0; n=0
def check(name,ok,got=""):
    global bad,n; n+=1
    if not ok: bad+=1; print("BAD",name,"\n   got:",got)
root=os.path.realpath(tempfile.mkdtemp(prefix="velodive-files-")); env=dict(os.environ,VELODIVE_TEST_SETTINGS="com.velodive.test.finder",VELODIVE_MEMORY=os.path.join(root,".mem.json"))
now=time.time(); DAY=86400
def month_back(k,day=14):
    t=time.localtime(now); y,m=t.tm_year,t.tm_mon-k
    while m<1: m+=12; y-=1
    return time.mktime((y,m,day,11,0,0,0,0,-1))
FILES=[("Documents/Paperwork/2026/Software/Old downloads/Supabase Invoice 1207.txt",now-3*DAY,"Supabase\nInvoice SB-2026-1207\nAmount due $45.80 by January 6, 2027\n"),
("Downloads/Sam ID Card.png",now-9*DAY,"x"),("Downloads/sam-id-front.jpg",now-200*DAY,"x"),("Downloads/Rental Agreement.txt",month_back(1),"No pets.\nEnds on 30 June."),
("Desktop/Budget 2026.csv",now-DAY,"a,b\n1,2\n"),("Desktop/beach.png",month_back(5),"x"),
("Documents/Clients/Glow Studio/Invoice 0041.txt",month_back(1,9),"Glow Studio, beauty and cosmetics\nTotal 300\n"),
("Documents/Clients/Roof Masters/Invoice 0042.txt",month_back(1,20),"Roof Masters\nTotal 900\n"),
("Documents/Clients/Roof Masters/Invoice 0039.txt",month_back(4),"Roof Masters\nTotal 100\n"),("Documents/tidy up.command",now-DAY,"echo hi\n")]
FILES+=[(f"Documents/Notes/{i//50}/meeting {i} notes.txt",now-(300+i)*DAY,"notes") for i in range(400)]
# A second home, for when a file is clearly the one. A paper for a month comes on the first of the next.
def said(k,form="%B %Y"): return time.strftime(form,time.localtime(month_back(k)))
root2=os.path.join(root,".second")
SURE=[(f"Documents/Pay/Payslip {said(k)}.txt",min(now-60,month_back(k-1,1)),"pay") for k in (1,2,3)]
SURE+=[(f"Documents/Bank/BankStatement_{said(2,'%Y%m')}.txt",min(now-60,month_back(1,3)),"bank"),
("Documents/Electricity bill.txt",now-11*DAY,"x"),("Downloads/Invoice 0041.txt",now-16*DAY,"x"),("Downloads/Invoice 0039.txt",now-90*DAY,"x"),
("Documents/Taxi receipt.txt",now-3*DAY,"x"),("Documents/Resume 2019.txt",now-900*DAY,"x"),("Documents/CV 2026.txt",now-20*DAY,"x"),
("Documents/Texas/Permit.txt",now-70*DAY,"x"),("Documents/Timesheet.txt",now-70*DAY,"x")]
SURE+=[(f"Desktop/Screenshot {i}.png",now-i*DAY,"x") for i in (1,2,3)]
for home,files in ((root,FILES),(root2,SURE)):
    for p,at,text in files:
        q=os.path.join(home,p); os.makedirs(os.path.dirname(q),exist_ok=True); open(q,"w").write(text); os.utime(q,(at,at))
def talk(*turns,at=root):
    if os.path.exists(env["VELODIVE_MEMORY"]): os.remove(env["VELODIVE_MEMORY"])      # each conversation starts new
    o=subprocess.run([cli,"--json","talk","--in",at,*turns],capture_output=True,text=True,timeout=90,env=env)
    try: return json.loads(o.stdout[o.stdout.index("{"):])["turns"]
    except Exception: print("NO ANSWER",turns,o.stdout[-300:],o.stderr[-300:]); return [{"files":[],"asked":"","said":"","steps":[],"summary":"","millis":0,"words":""}]*len(turns)
def opened(t): return next((s[5:] for s in t["steps"] if s.startswith("open ")),"")
def run():
    t=talk("open supabase invoice 1207"); check("opens the one, five folders down",opened(t[0]).endswith("Supabase Invoice 1207.txt"),t[0])
    check("in under a second",t[0]["millis"]<1000,t[0]["millis"])
    t=talk("find Sam ID.png in my downloads folder","the second one"); check("a wrong name shows the close ones","Sam ID Card.png" in t[0]["files"][:2] and "?" in t[0]["asked"],t[0])
    check("then the second one opens",opened(t[1])!="",t[1])
    t=talk("find subabase invoise"); check("misspelled",t[0]["files"][:1]==["Supabase Invoice 1207.txt"],t[0])
    t=talk("find the invoices from last month","the roof one"); check("by month",sorted(t[0]["files"])==["Invoice 0041.txt","Invoice 0042.txt"],t[0]); check("by what it's about",opened(t[1]).endswith("0042.txt"),t[1])
    t=talk("find the invoice for Glow Studio"); check("by the client's name",t[0]["files"]==["Invoice 0041.txt"],t[0])
    t=talk("find the invoice for the beauty client from last month"); check("by what is written inside","Invoice 0041.txt" in t[0]["files"][:1],t[0])
    t=talk("find the rental agreement","yes"); check("the voice says no file name",t[0]["aloud"]=="I found it. Should I open it?" and t[1]["aloud"]=="Opened it.",t)
    t=talk("find meeting notes","show me all of them"); check("all of them, not the next few",len(t[1]["files"])>24 and "all" in t[1]["asked"],(len(t[1]["files"]),t[1]["asked"]))
    t=talk("find the rental agreement","yes"); check("found, asks",t[0]["asked"].endswith("?") and t[0]["files"]==["Rental Agreement.txt"],t[0]); check("yes opens it",opened(t[1]).endswith("Rental Agreement.txt"),t[1])
    t=talk("find invoice","click:2"); check("a click opens that one",len(t[0]["files"])>2 and opened(t[1]).endswith(t[0]["files"][1]),t)
    t=talk("find invoice","point:3","open this one"); check("pointing",opened(t[1]).endswith(t[0]["files"][2]) if len(t[0]["files"])>2 else False,t)
    t=talk("find invoice","none of these"); check("none of these",not opened(t[1]) and "word" in t[1]["asked"],t[1])
    t=talk("find meeting notes","show more"); check("more",t[0]["more"]>0 and len(t[1]["files"])>0 and not set(t[0]["files"])&set(t[1]["files"]),(t[0]["more"],t[1]))
    t=talk("open tidy up.command"); check("asks before something that runs","ASKS FIRST" in t[0]["steps"],t[0])
    t=talk("find the zebra quantum ledger file"); check("nothing like it",not t[0]["files"] and "couldn't find" in t[0]["asked"].lower(),t[0])
    t=talk("find the picture beach"); check("a kind said before the name",t[0]["files"][:1]==["beach.png"],t[0])
    t=talk("find invoice","open the one from Glow Studio"); check("by its folder",opened(t[1]).endswith("0041.txt"),t[1])
    t=talk("open the budget from this month"); check("by when it was changed",opened(t[0]).endswith("Budget 2026.csv"),t[0])
    t=talk("how much is the supabase invoice"); check("reads it: found and opened",opened(t[0]).endswith("1207.txt"),t[0])
def flow():
    def none(t): return not t["files"] and not any(s.startswith(("open ","read ")) and s!="open Safari" for s in t["steps"])
    for next in ["open safari","play some music","volume up","take a screenshot","scroll down","go back","never mind"]:
        t=talk("find the zebra quantum ledger file",next); check(f"after a miss, {next!r} is a request of its own","couldn't find" not in t[1]["asked"].lower() and none(t[1]),t[1])
    t=talk("find the zebra quantum ledger file","budget"); check("after a miss, another word from the name",t[1]["files"][:1]==["Budget 2026.csv"],t[1])
    t=talk("find the zebra quantum ledger file","walrus","budget"); check("and a third word",t[2]["files"][:1]==["Budget 2026.csv"],t[2])
    t=talk("find invoice","none of these","no","open safari"); check("no ends it","couldn't" not in t[2]["asked"] and none(t[3]),t[2:])
    t=talk("find the two invoices from last month","open both"); check("open both opens both",sum(s.startswith("open ") for s in t[1]["steps"])==2,t[1])
    t=talk("find all the invoices and move them to a folder called bills"); check("all of them go to the AI, no which one","?" not in t[0]["asked"] and not opened(t[0]),t[0])
    t=talk("open all the invoices from last month"); check("all of them open",sum(s.startswith("open ") for s in t[0]["steps"])==2,t[0])
    t=talk("find invoice","the first one","open the budget","what does it say"); check("it is the one just opened",t[3]["files"]==["Budget 2026.csv"],t[3])
    t=talk("find invoice","the first one","yeah"); check("yeah after opening isn't choosing again",none(t[2]) and "fit" not in t[2]["asked"],t[2])
    t=talk("find the invoices from last month","the first one","open the other one"); check("the other one is the other one",opened(t[2]) and opened(t[2])!=opened(t[1]),t[1:])
    t=talk("how much is the total on the invoices from last month","click:1","click:1"); check("a second click only opens",opened(t[2])!="" and not any(s.startswith("read") for s in t[2]["steps"]),t[2])
    t=talk("find the invoice and email it to sam","open the budget"); check("a new file is only opened",opened(t[1]).endswith("Budget 2026.csv"),t[1])
    t=talk("find meeting notes",*["show more"]*18); names=[f for x in t for f in x["files"]]; check("show more reaches all of them, each once",len(set(names))==400 and "all of them" in t[-1]["asked"],(len(names),len(set(names)),t[-1]["asked"]))
    t=talk("open the budget","away:","delete this"); check("this is something else once the window is gone",none(t[1]),t[1])
    t=talk("open the budget","away:","summarize this page"); check("this page is no file",none(t[1]),t[1])
    t=talk("open the budget","how much is this laptop"); check("this laptop is no file",none(t[1]),t[1])
    for w in ["i need a new laptop","give me the weather report","show me the lyrics","open a google doc","when does the movie start"]:
        t=talk(w); check(f"{w!r} isn't about a file",none(t[0]) and not t[0]["asked"],t[0])
    # What the second look before 1.0.15 found (23 Dec 2026).
    t=talk("show me my recent files"); check("the recent files: the last dozen",len(t[0]["files"])==12 and not opened(t[0]) and t[0]["more"]==0,t[0])
    t=talk("open the file i just downloaded"); check("the latest download",opened(t[0]).endswith("Downloads/Sam ID Card.png"),t[0])
    for w in ["open the first video","open the second picture","open the next video","open the first two videos","watch the latest casey video","play the latest episode of my podcast"]:
        t=talk(w); check(f"{w!r} is on the page in front",none(t[0]) and not t[0]["asked"],t[0])
    t=talk("open the budget","select all"); check("select all is no choice",none(t[1]),t[1])
    t=talk("find the invoices from last month","open all but the glow studio one"); check("all but one isn't that one",not opened(t[1]).endswith("0041.txt"),t[1])
    t=talk("find the invoices from last month","don't open the first one"); check("don't is no yes",none(t[1]),t[1])
    t=talk("open the budget","away:","open the first result"); check("the first result is on the page in front",none(t[1]),t[1])
    t=talk("find the invoice and delete it","open the second one"); check("open is only open",opened(t[1])!="",t[1])
    t=talk("open the rentel agreemant"); check("a close name still counts",t[0]["files"][:1]==["Rental Agreement.txt"],t[0])
    p=os.path.join(root,"Downloads/passing slip.txt"); open(p,"w").write("x"); q=os.path.join(root,"Documents/passing slip.txt")
    t=talk("open invoice 12"); check("a longer number is asked about",not opened(t[0]) and t[0]["asked"]!="",t[0])
    os.remove(p)
    many=[os.path.join(root,f"Documents/Sorted/part {i}.txt") for i in range(16)]; os.makedirs(os.path.dirname(many[0]),exist_ok=True)
    for m in many: open(m,"w").write("Signed with the walrus agency\n")
    t=talk("find all the files called walrus agency and move them to a folder called done"); check("all that have it inside, not close names",not t[0]["files"] or all(x.startswith("part ") for x in t[0]["files"]),t[0])
    shutil.rmtree(os.path.dirname(many[0]))
    t=talk("find the rental agreement","move:1","yes","yes"); check("a file that moved is found again","Moved here" in t[1]["asked"] and "Moved here" in opened(t[2]),t)
    if os.path.exists(os.path.join(root,"Moved here/Rental Agreement.txt")): os.replace(os.path.join(root,"Moved here/Rental Agreement.txt"),os.path.join(root,"Downloads/Rental Agreement.txt"))
    t=talk("find the invoices from last month","lose:1","the first one"); check("a file that is gone: the others again",len(t[1]["files"])==1 and "isn't there" in t[1]["asked"],t[1])
def sure():
    def one(words): return talk(words,at=root2)[0]
    t=one(f"open the payslip from {said(2,'%B')}"); check("the month in the name, not only the date",t["files"]==[f"Payslip {said(2)}.txt",f"Payslip {said(3)}.txt"] and not opened(t),t)
    t=one(f"open the bank statement from {said(2,'%B')}"); check("the month in numbers",opened(t).endswith(f"{said(2,'%Y%m')}.txt"),t)
    t=one("open my tax file"); check("part of a longer word is asked about",not opened(t) and t["files"]==["Taxi receipt.txt"],t)
    t=one("open my latest invoice"); check("a newer bill is no invoice",not opened(t) and t["files"][:1]==["Invoice 0041.txt"],t)
    t=one("open my latest resume"); check("a cv is a resume",opened(t).endswith("CV 2026.txt"),t)
    t=one("open my last two screenshots"); check("two were asked for",[os.path.basename(s) for s in t["steps"] if s.startswith("open ")]==["Screenshot 1.png","Screenshot 2.png"],t)
    t=one("open my latest screenshot"); check("the latest one opens",opened(t).endswith("Screenshot 1.png"),t)
    t=one("open the permit in the taxes folder"); check("a folder only nearly called that",not opened(t) and t["files"]==["Permit.txt"] and "with Taxes." in t["asked"],t)
    t=one("open the permit in the texas folder"); check("the folder itself",opened(t).endswith("Permit.txt"),t)
    t=one("find the permit in the finance folder in downloads"); check("both folders by name","Finance and Downloads" in t["asked"],t)
def lines(cmd,label):
    o=subprocess.run(cmd,capture_output=True,text=True,timeout=60,env=env); print(o.stdout.strip()[-1800:]); check(label,o.returncode==0,o.stderr[-200:])
try:
    subprocess.run(["defaults","write","com.velodive.test.finder","confirmRisky","-bool","true"])
    run(); flow(); sure()
    for l in open(os.path.join(here,"risky-cases.tsv")).read().strip().split("\n"):
        want,said,meant=l.split("\t"); got=subprocess.run([cli,"risky",said,meant],capture_output=True,text=True,timeout=20,env=env).stdout.strip(); check(f"{said} -> {meant}",got==want,got)
    lines([cli,"file-words",os.path.join(here,"file-word-cases.tsv")],"words")
finally:
    shutil.rmtree(root); subprocess.run(["defaults","delete","com.velodive.test.finder"],capture_output=True)
print(f"{n-bad} of {n} right"); sys.exit(bad>0)
