using System.Buffers.Binary;
using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using LogcatMini.Core;

static class WorkspaceChecks
{
    static LogRecord Row(long id,string text,string tag="Tag",Level level=Level.Info,string time="12:34:56.123")=>
        LogParser.Parse($"2026-12-16 {time} 123 456 {"VDIWEF"[(int)level]} {tag}: {text}",id)!;
    public static async Task Run(Action<bool,string> check)
    {
        LogBuffer Merge(params string[] values){var result=new LogBuffer();result.Append(values.Select((text,i)=>Row(i+1,text)));return result;}
        check(Merge("part=1/2 data=a","part=2/2 data=b").Entries.Single().Message=="data=ab","numbered envelope");
        check(Merge("seq=foo part=1/2 a","seq=foo part=2/2 b").Entries.Single().Message=="seq=foo ab","sequence without data field");
        check(Merge("seq=foo part=1/2 a","seq=fooz part=2/2 b").Entries.Count==2,"interleaved sequence IDs never merge");
        check(Merge("(1/2) abc","(2/2)  def").Entries.Single().Message=="abc def","counted parts preserve payload spaces");
        check(Merge("part_0: [","part_1: 2","part_2: ]").Entries.Single().Message=="[2]","zero-based complete JSON");
        check(Merge("part_0: [","part_1: 2").Entries.Count==2,"incomplete zero-based stays raw");
        var http=new LogBuffer();http.Append([Row(1,"{\"outer\":[","okhttp.OkHttpClient"),Row(2,"{\"a\":","okhttp.OkHttpClient"),Row(3,"1}","okhttp.OkHttpClient")]);
        check(http.Entries.Count==3,"inner OkHttp object is not the outer response");
        http.Append([Row(4,"]}","okhttp.OkHttpClient")]);check(http.Entries.Single().Parts==4,"complete OkHttp across batches");
        var rule=new MergeRule("Custom","request={key} [{index}/{total}] {body}",Tag:"tag",RequireJson:true);
        var original=Merge("request=a [1/2] {\"n\":","request=a [2/2] 1}");
        var merged=original.Rebuilt([rule]);check(merged.Entries.Single().Message=="{\"n\":1}"&&merged.Rebuilt([]).Entries.SequenceEqual(original.Entries),"reversible custom template");
        check(merged.Rebuilt([rule with {Enabled=false}]).Entries.Count==2,"disabled rules restore originals");
        var advanced=rule with {IsRegex=true,Pattern=@"(?<prefix>request=(?<key>\w+) )\[(?<index>\d+)/(?<total>\d+)\] (?<body>.*)"};
        check(original.Rebuilt([advanced]).Entries.Single().Message.StartsWith("request=a {"),"named regex captures preserve prefix");
        bool invalid=false;try{(rule with {Pattern="{body}{body}"}).Compile();}catch(ArgumentException){invalid=true;}check(invalid,"invalid rule is rejected");
        var r=merged.Entries.Single();check(LogAnalysis.Contains(r,2)&&LogAnalysis.Since(r,2)&&!LogAnalysis.Since(r,3),"merged row survives boundary inside source parts");
        check(LogAnalysis.Trace(Row(1,"{\"trace_id\":\"Ab-7\"}"))=="Ab-7"&&LogAnalysis.Trace(Row(2,"?trace_id=Ab-72&x=1"))=="Ab-72","request traces use exact IDs");
        check(LogAnalysis.Trace(Row(1,"trace_id=a trace_id=b"))==null&&LogAnalysis.Trace(Row(2,"trace_id=unknown"))==null,"ambiguous and placeholder traces rejected");
        check(LogAnalysis.Interval(r,r with {Time="12:34:56.323"})?.TotalMilliseconds==200&&LogAnalysis.Interval(r,r with {Time="12:34:56.000"})==null&&LogAnalysis.Interval(r,r with {Date="12-17"})==null,"time difference rejects clock rollback and another date");
        var diff=LogAnalysis.Compare("""{"k":1,"k":2,"time":1,"a":[3]}""","""{"k":1,"k":4,"time":2,"a":[3,5]}""",true);
        check(diff.Count==2&&diff.Any(d=>d.Path.EndsWith("#2")&&d.Before=="2"&&d.After=="4")&&diff.Any(d=>d.Path.EndsWith("[1]")),"JSON comparison handles repeated keys and array positions");
        var stack=new[]{"FATAL EXCEPTION: main","Process: app","AppException: 123","at android.view.View","at app.Main.run(Main.kt:1)"};
        var groups=LogAnalysis.Groups(stack.Concat(stack).Select((s,i)=>Row(i+1,s,"AndroidRuntime",Level.Error)).ToArray());
        check(groups.Count==1&&groups[0].Count==2&&groups[0].Frame!.Contains("app.Main"),"Java crash grouping by exception and first application frame");
        check(!LogFiles.Mask("Authorization: Bearer SECRET value").Contains("SECRET")&&!LogFiles.Mask("Cookie: id=SECRET value").Contains("value"),"mask full header values");
        check(!LogFiles.Mask("""{"token":"secret value","a":{"gaid":"secret"}}""").Contains("secret")&&!LogFiles.Mask("?s=secret&x=keep").Contains("secret"),"mask nested fields and URL query");
        check(!LogFiles.Mask("token%3Dsecret").Contains("secret")&&!LogFiles.Mask("""{"password":{"x": "secret"}}""").Contains("secret"),"hide encoded and composite secrets");
        var temp=Directory.CreateTempSubdirectory("logcat-mini-check-").FullName;
        try
        {
            var path=Path.Combine(temp,"试用.log");LogRecord[] snapshot=[Row(1,"device_id=secret ok=true"),Row(2,"abc")];
            LogFiles.Export(path,snapshot,"sensitive","com.example.app",true);
            var file=LogFiles.Read(path,[]);
            check(file.Entries.Count==2&&!File.ReadAllText(path).Contains("sensitive")&&!file.Entries[0].Raw.Contains("secret")&&snapshot[0].Raw.Contains("secret"),"redacted export hides serial and leaves memory untouched");
            File.WriteAllText(path,"keep");try{LogFiles.Export(path,snapshot,"","",false,null,new CancellationToken(true));}catch(OperationCanceledException){}
            check(File.ReadAllText(path)=="keep"&&Directory.GetFiles(temp).Length==1,"cancel preserves existing file and removes staging file");
            File.WriteAllText(path,Row(1,"hello").Raw+"\r\n  at X\n中文");file=LogFiles.Read(path,[]);
            check(file.Entries.Count==3&&file.Entries[1].Tag=="Tag"&&file.Entries[2].Message=="中文","offline UTF-8 keeps continuation lines");
            File.WriteAllBytes(path,[0xff,0x00]);invalid=false;try{LogFiles.Read(path,[]);}catch(InvalidDataException){invalid=true;}
            check(invalid,"binary log input rejected");
            File.WriteAllText(Path.Combine(temp,OperatingSystem.IsWindows()?"gradlew.bat":"gradlew"),"");
            string dir=Path.Combine(temp,"app","build","outputs","apk","debug");Directory.CreateDirectory(dir);string apk=Path.Combine(dir,"app-debug.apk");File.WriteAllBytes(apk,[1]);
            File.WriteAllText(Path.Combine(dir,"output-metadata.json"),"""{"variantName":"debug","applicationId":"com.example.app","elements":[{"filters":[],"outputFile":"app-debug.apk"}]}""");
            var project=new LocalProject(temp,"com.example.app");check(project.Artifact()==apk,"Gradle metadata resolves a single matching APK");
            invalid=false;try{(project with {Package="com.example.other"}).Artifact();}catch(IOException){invalid=true;}check(invalid,"APK mismatch blocks installation");
            var saved=new Preferences{Aliases=new(){{"phone","主力机"}},MergeRules=[rule],ManualClipboard=["phone"],Projects=new(){{project.Package,project}}};
            saved.Save(path);var restored=Preferences.Load(path);
            check(restored.Aliases["phone"]=="主力机"&&restored.ManualClipboard.Contains("phone")&&restored.MergeRules.Single()==rule&&restored.Projects[project.Package]==project,"device options, merge rules and project bindings persist");
        }finally{Directory.Delete(temp,true);}
        var mirror=PhoneTools.Mirror("scrcpy.exe","my adb.exe",new("target","phone","device"),true,true);
        check(mirror.ArgumentList.Contains("--no-clipboard-autosync")&&mirror.ArgumentList.Contains("--keyboard=uhid")&&mirror.Environment["ADB"]=="my adb.exe"&&mirror.ArgumentList[1]=="target","scrcpy receives selected ADB, device and clipboard mode");
        var zero=PhoneTools.ParseId("""INSTRUMENTATION_RESULT: logcatMiniInfo={"schema":1,"permissionGranted":true,"status":"zero","gaid":"00000000-0000-0000-0000-000000000000"}""");
        check(zero.Id==Guid.Empty.ToString(),"zero GAID is recognized explicitly");
        var named=Row(1,"POST request debug, https://example.invalid/test, params:{\"s\":\"a+/=\"}");
        var request=ReplayRequest.Import(named,[named]);check(request.Method=="POST"&&request.Url=="https://example.invalid/test"&&request.ReadS(0)=="a+/=","named HttpMobileClient POST preserves params");
        var get=new ReplayRequest(Url:"https://example.invalid/?a=bare&&s=%2B%2F%3D&flag",Body:"retained");
        using(var prepared=get.Prepare())check(get.ReadS(2)=="+/="&&get.WriteS("x+y",2).Url.EndsWith("a=bare&&s=x%2By&flag")&&prepared.Content==null,"GET query write preserves other bytes and omits retained body");
        var lines=new[]{Row(1,"--> POST https://example.invalid/a"),Row(2,"Content-Type: application/json"),Row(3,""),Row(4,"{\"a\":5}"),Row(5,"--> END POST"),Row(6,"--> POST https://example.invalid/b")};
        var ok=ReplayRequest.Import(lines[3],lines);check(ok.Body=="{\"a\":5}"&&ok.Url.EndsWith("/a")&&ok.Headers.StartsWith("Content-Type"),"OkHttp import stops at request boundary");
        var traces=new[]{Row(1,"--> POST https://example.invalid/a trace_id=A"),Row(2,"--> POST https://example.invalid/b trace_id=B"),
            Row(3,"request headers trace_id=A"),Row(4,"{\"Content-Type\":\"application/json\"}"),Row(5,"request body trace_id=B\n{\"wrong\":true}"),
            Row(6,"request body trace_id=A"),Row(7,"{\"s\":\"only-A\"}"),Row(8,"<-- 200 https://example.invalid/a trace_id=A")};
        foreach(int i in new[]{0,6,7})
        {
            var imported=ReplayRequest.Import(traces[i],traces);
            check(imported.Url.EndsWith("/a")&&imported.Headers=="Content-Type: application/json"&&imported.ReadS(0)=="only-A","interleaved traces reunite physical header/body lines");
        }
        var chunked=new[]{Row(1,"--> POST https://example.invalid/chunk trace_id=C"),Row(2,"request body [1/2] trace_id=C\n{\"s\":\""),Row(3,"request body [2/2] trace_id=C\nvalue\"}")};
        check(ReplayRequest.Import(chunked[0],chunked).ReadS(0)=="value"&&ReplayRequest.Import(chunked[0],chunked[..2]).Body=="","request import requires complete numbered payloads");
        await LoopbackReplay(check);
        using(var rsa=RSA.Create(2048)){string encoded=ReplayPacket.Encrypt("中文 test",rsa);check(ReplayPacket.Decrypt(encoded,rsa)=="中文 test","local packet round-trip using a temporary test RSA key");}
        check(ProjectWallet.Normalize("000070.03000000")=="70.03"&&ProjectWallet.Normalize("-1")==null&&ProjectWallet.Normalize("1.123456789")==null,"wallet amounts stay decimal and bounded");
        var state=new ProjectState(1,12345,"com.example.app","Preview","https://example.invalid",Guid.NewGuid().ToString(),"1","local","account",null,null,null,true,false,false,
            [new("ads","模拟广告","off",[])],["settings","production","open","start"],null);
        var parsed=ProjectState.Parse(JsonSerializer.SerializeToUtf8Bytes(state,JsonSerializerOptions.Web),state.PackageID,state.Uid);
        check(parsed.Allows("ads","on")&&!parsed.Allows("ads","invalid")&&!parsed.Allows("start")&&parsed.Allows("production")&&!(parsed with {Covered=true}).Allows("open"),"verification actions constrained by foreground page and device permissions");
        invalid=false;try{ProjectState.Parse(JsonSerializer.SerializeToUtf8Bytes(state,JsonSerializerOptions.Web),state.PackageID,1);}catch(IOException){invalid=true;}check(invalid,"mismatched project UID rejected");
        check(ProjectBridge.ValidEndpoint($"lcm_{Guid.NewGuid()} {Guid.NewGuid()}{Guid.NewGuid()}")&&!ProjectBridge.ValidEndpoint("diagnostic output"),"only valid debug connection metadata accepted");
        await Exchange(check,false);await Exchange(check,true);
        using var page=JsonDocument.Parse("""{"total":2,"list":[{"publicIp":"192.0.2.12","id":"3","version":2,"status":"RUNNING"},{"publicIp":"192.0.2.1","id":8,"version":0,"status":"STOPPED"}]}""");
        check(BastionHost.Match(page.RootElement,"192.0.2.1").Id.GetInt32()==8,"exact bastion IP, no partial matches");
        invalid=false;try{BastionApp.Ip("192.0.2.1 /admin");}catch(ArgumentException){invalid=true;}check(invalid,"non-address rejected before remote desktop launch");
    }
    static async Task LoopbackReplay(Action<bool,string> check)
    {
        using var listener=new TcpListener(IPAddress.Loopback,0);listener.Start();
        using var timeout=new CancellationTokenSource(5000);var token=timeout.Token;
        var target="http://127.0.0.1:"+((IPEndPoint)listener.LocalEndpoint).Port+"/echo?flag";
        var request=new ReplayRequest("QA","POST",target,"Content-Type: application/json\nContent-Length: 9999","{\"test\":123}");
        var task=request.Send(token);using var peer=await listener.AcceptTcpClientAsync(token);
        var stream=peer.GetStream();using var input=new StreamReader(stream,Encoding.ASCII,leaveOpen:true);
        string? first=await input.ReadLineAsync(token);var headers=new List<string>();
        while(await input.ReadLineAsync(token) is {Length:>0} line)headers.Add(line);
        char[] body=new char[request.Body.Length];await input.ReadBlockAsync(body.AsMemory(),token);
        check(first=="POST /echo?flag HTTP/1.1"&&new string(body)==request.Body&&headers.Any(h=>h=="Content-Length: "+request.Body.Length),"loopback HTTP keeps query, exact wire body and recalculates length");
        await stream.WriteAsync("HTTP/1.1 302 Found\r\nLocation: /other\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}"u8.ToArray(),token);
        var reply=await task;check(reply.Status==302&&reply.Body=="{}"&&!listener.Pending(),"loopback HTTP returns redirect without following it");
    }
    static async Task Exchange(Action<bool,string> check,bool corrupt)
    {
        using var listener=new TcpListener(IPAddress.Loopback,0);listener.Start();
        using var timeout=new CancellationTokenSource(5000);var token=timeout.Token;
        using var client=new TcpClient();await client.ConnectAsync((IPEndPoint)listener.LocalEndpoint,token);
        using var peer=await listener.AcceptTcpClientAsync(token);
        byte[] key=RandomNumberGenerator.GetBytes(72),challenge=RandomNumberGenerator.GetBytes(16),payload="request"u8.ToArray(),reply="reply"u8.ToArray();
        byte[] Sign(byte n,byte[] data)=>HMACSHA256.HashData(key,(byte[])[..challenge,n,..data]);
        var wire=peer.GetStream();var exchange=ProjectBridge.Exchange(client.GetStream(),key,payload,token);
        await wire.WriteAsync(challenge,token);byte[] sent=new byte[4+payload.Length+32];await wire.ReadExactlyAsync(sent,token);
        check(BinaryPrimitives.ReadInt32BigEndian(sent)==payload.Length&&sent[4..^32].SequenceEqual(payload)&&sent[^32..].SequenceEqual(Sign(0,payload)),"verification frame authenticates challenge and request");
        var signature=Sign(1,reply);if(corrupt)signature[0]^=1;
        await wire.WriteAsync((byte[])[0,0,0,(byte)reply.Length,..reply,..signature],token);
        bool rejected=false;try{var value=await exchange;check(value.SequenceEqual(reply),"authenticated debug reply accepted");}catch(IOException){rejected=true;}
        check(rejected==corrupt,"invalid reply cannot be used as a receipt");
    }
}
