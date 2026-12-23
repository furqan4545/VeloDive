"""The email step, without a model or a browser. usage: check-mail.py build/velodive-cli
From the run in a real Gmail on 23 Dec 2026: a finished email was called not done, and "Hello," went over all of it."""
import subprocess,sys
bad=n=0
def case(name,args,want=None,has=(),never=()):
    global bad,n; n+=1
    o=subprocess.run([sys.argv[1],"mail",*args],capture_output=True,text=True,timeout=20).stdout.rstrip("\n")
    why=([f"got {o!r}"] if want is not None and o!=want else [])+[f"missing {h!r} in {o!r}" for h in has if h not in o]+[f"must not say {x!r}: {o!r}" for x in never if x in o]
    bad+=bool(why); print(("BAD " if why else "ok  ")+name+("\n     "+"\n     ".join(why) if why else ""))
offer="Would you like me to email billing@example.com about this invoice?"; think="has to be understood"
body="Hello,\n\nI am writing about Supabase Invoice 1207. I see the amount due is $45.80, due January 6, 2027.\n\nI will pay next month.\n\nThank you"
link="https://mail.google.com/mail/?view=cm&to=billing@example.com&su=Supabase Invoice 1207&body="+body.replace("\n","\\n")
said="Yes, write to them that I'll pay next month, but don't send it yet."
hold="Leave it open and don't send it."
# a yes, with what to write
case("yes, … but don't send it yet",["yes",offer,said],has=["Email billing@example.com about this invoice","write to them that I'll pay next month. "+hold])
for t in ("Yes, tell them I'll pay next month","Sure, write that I'll pay in January."): case(t,["yes",offer,t],has=["Email billing@example.com"],never=["don't send"])
for t in ("Yes, tell them I'll pay next month and don't send it","Yes please, write to them I pay in January. Don’t send the email just yet.","ok tell them I'll pay next month but please do not send that for now"):
    case(t,["yes",offer,t],has=["Email billing@example.com",hold])
for t in ("Yes, but tell them I can't pay it before March","Yes, write to Sam instead","No, don't send it","Yes, but don't send it yet","Yes, tell them not to send it again","Yes, tell them don't send it to my old address","Yes, tell Sam that they don't send it"):
    case(t+" -> thinks first",["yes",offer,t],want=think)
case("Yes, tell them that we never send it",["yes",offer,"Yes, tell them that we never send it"],has=["tell them that we never send it"],never=["Leave it open"])
case("no offer was made",["yes","Which one do you mean?",said],want=think)
# is the opened email done?
case("the opened email is done",["done",said,link,body],want="accepted")
case("its text laid out by the page",["done",said,link,body.replace("\n\n","\n")],want="accepted")
case("words in quotes still have to be there",["done",'write "I will never pay" to them',link,body],has=["doesn't contain"])
case("plain typing is still checked",["done","type hello world","https://mail.google.com/mail/?view=cm&to=a@b.co","something else"],has=["hello world"])
# what fits in which box
case("Gmail's tall text field takes every line",["type","textfield","898",body],want=body)
case("a text area does",["type","textarea","30",body],want=body)
one=" ".join(x for x in body.split("\n") if x)
for role,h in (("textfield","22"),("textfield","56"),("searchfield","120"),("combobox","120")): case(f"a {role} {h} high gets one line",["type",role,h,body],want=one)
meant='Write a draft email to billing@example.com about "/Users/sam/Paperwork/2026/Supabase Invoice 1207.pdf" ($45.80 due January 6, 2027) saying I\'ll pay next month, without sending it'
case("the file's path isn't the email's text",["done",meant,link,body],want="accepted")
for how in ("about the Supabase invoice ","and attach ","with the file ","using ","about the invoice at "):
    case(f"nor after “{how.strip()}”",["done",meant.replace('about "',how+'"'),link,body],want="accepted")
def typed(t,want):
    global bad,n; n+=1
    o=subprocess.run([sys.argv[1],"typed",t],capture_output=True,text=True,timeout=20).stdout.split("-> checks for: ")[-1].strip()
    ok=o==(f"“{want}”" if want else "nothing"); bad+=not ok; print(("ok  " if ok else "BAD ")+f"{t}  -> {o}")
typed(meant,"")
for t,w in (('write my name in "notes.txt"',"my name"),('write "on my way" to "Sam"',"on my way"),('write to "Sam" that I am late',""),('type in the body: "See you at 5"',"see you at 5"),
            ('write an email about "Lunch" saying "See you at 5"',"see you at 5"),('type "/usr/bin" in the terminal',"/usr/bin"),('type "team@example.com" in the To field, then type in the body: "Hi all"',"hi all"),
            ('in the file "notes.txt" type "hello"',"hello"),('open Notes and write I am Ali',"i am ali"),('type hello world',"hello world"),('write an email to sam@example.com saying "hi there"',"hi there"),('write a poem called "Rain"',""),('type in the box "hello"',"hello"),('write in the note "buy milk"',"buy milk"),
            ('type in the box "hello" and press enter',"hello"),('write in the note "buy milk" and save it',"buy milk"),('write in "Shopping list" that we need milk',""),
            ('type into the To field "team@example.com"',""),('write an email with the file "report.pdf" saying "here it is"',"here it is"),('write an email to a@b.co about the contract "Acme 2026" saying I agree',""),
            ('write an email to Sam saying "I read report.pdf"',"i read report.pdf"),('type the path "/usr/bin" in the terminal',"/usr/bin"),
            ('write an email with "I will be late"',"i will be late"),('write into "notes.txt" that I am late',"")): typed(t,w)
print(f"{n} cases, {bad} bad"); sys.exit(bad>0)
