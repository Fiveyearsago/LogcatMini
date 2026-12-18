using System.Diagnostics;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace LogcatMini.Core;
public sealed record BuildVariant(string Name,string ApplicationId,string BuildType)
{
    public override string ToString()=>$"{Name}  ·  {ApplicationId}";
}
public sealed record LocalProject(string Root,string Package,string Module="app",string Variant="debug",string Jdk="",string Sdk="",bool LowMemory=true)
{
    const string Marker="LOGCAT_MINI_VARIANT_V1:";
    const string Discovery="""
        import groovy.json.JsonOutput
        gradle.beforeProject { p ->
            p.pluginManager.withPlugin('com.android.application') {
                def variants = []
                def components = p.extensions.findByName('androidComponents')
                components.onVariants(components.selector().all()) { v -> variants.add(v) }
                p.tasks.register('logcatMiniDiscoverApplicationVariants') {
                    doLast {
                        variants.each { v ->
                            def entry = [name: v.name, applicationId: v.applicationId.get(), buildType: v.buildType]
                            println('LOGCAT_MINI_VARIANT_V1:' + JsonOutput.toJson(entry))
                        }
                    }
                }
            }
        }
        """;
    string Wrapper=>OperatingSystem.IsWindows()?"gradlew.bat":"gradlew";
    public void Validate(bool discover=false)
    {
        if(!Path.IsPathFullyQualified(Root)||!File.Exists(Path.Combine(Root,Wrapper)))throw new IOException("请选择包含 "+Wrapper+" 的受信任项目根目录。");
        if(!Regex.IsMatch(Module,@"\A[A-Za-z0-9_-]+(:[A-Za-z0-9_-]+)*\z")||!discover&&(!AndroidPackage.ValidPackage(Package)||!Regex.IsMatch(Variant,@"\A[A-Za-z][A-Za-z0-9_]*\z")))
            throw new ArgumentException("请核对包名、模块和构建变体。");
    }
    public string Artifact()
    {
        Validate();
        var output=Path.Combine(Root,Module.Replace(':',Path.DirectorySeparatorChar),"build","outputs","apk");
        var found=new List<string>();
        var options=new EnumerationOptions{RecurseSubdirectories=true,AttributesToSkip=FileAttributes.ReparsePoint};
        foreach(var file in Directory.EnumerateFiles(output,"output-metadata.json",options))
        {
            using var doc=JsonDocument.Parse(File.ReadAllBytes(file));var m=doc.RootElement;
            if(!Variant.Equals(m.GetProperty("variantName").GetString(),StringComparison.OrdinalIgnoreCase))continue;
            if(m.GetProperty("applicationId").GetString()!=Package)throw new IOException("产物包名与关联包名不符，已停止安装。");
            var elements=m.GetProperty("elements");
            if(elements.GetArrayLength()!=1||elements[0].GetProperty("filters").GetArrayLength()!=0)throw new IOException("仅支持单个通用 APK。");
            var name=elements[0].GetProperty("outputFile").GetString()??"";
            if(name!=Path.GetFileName(name)||name.Contains('\\')||!name.EndsWith(".apk",StringComparison.OrdinalIgnoreCase))throw new IOException("产物文件名无效。");
            string path=Path.Combine(Path.GetDirectoryName(file)!,name);
            if(!File.Exists(path)||new FileInfo(path).Length==0||File.GetAttributes(path).HasFlag(FileAttributes.ReparsePoint))throw new IOException("找不到有效的 APK 文件。");
            found.Add(path);
        }
        return found.Count==1?found[0]:throw new IOException("找不到唯一的 "+Variant+" APK，请检查模块和 output-metadata.json。");
    }
    public static async Task<string> Execute(ProcessStartInfo start,Action<string>? line,CancellationToken token)
    {
        start.UseShellExecute=false;start.CreateNoWindow=true;start.RedirectStandardError=start.RedirectStandardOutput=true;
        using var p=Process.Start(start)??throw new IOException("无法启动 "+start.FileName);
        using var cancel=token.Register(()=>{try{p.Kill(true);}catch(InvalidOperationException){}});
        var text=new StringBuilder();
        async Task Pump(StreamReader reader)
        {
            while(await reader.ReadLineAsync(token) is {} value)
            {
                lock(text)
                {
                    text.AppendLine(value);if(text.Length>260000)text.Remove(0,text.Length-240000);
                    line?.Invoke(value);
                }
            }
        }
        await Task.WhenAll(Pump(p.StandardOutput),Pump(p.StandardError),p.WaitForExitAsync(token));
        token.ThrowIfCancellationRequested();
        if(p.ExitCode!=0)throw new IOException("进程退出码 "+p.ExitCode+"，请查看输出。");
        return text.ToString();
    }
    public async Task<List<BuildVariant>> Gradle(bool discover,Action<string> log,CancellationToken token)
    {
        Validate(discover);
        string script="logcat-mini-"+Guid.NewGuid().ToString("N")+".gradle";
        string temp=Path.Combine(Path.GetTempPath(),script);
        var task=":"+Module+":"+(discover?"logcatMiniDiscoverApplicationVariants":"assemble"+char.ToUpperInvariant(Variant[0])+Variant[1..]);
        var start=new ProcessStartInfo{WorkingDirectory=Root};
        if(OperatingSystem.IsWindows())
        {
            start.FileName=Path.Combine(Environment.SystemDirectory,"cmd.exe");
            start.ArgumentList.Add("/d");start.ArgumentList.Add("/c");start.ArgumentList.Add(@".\gradlew.bat");
        }
        else start.FileName=Path.Combine(Root,Wrapper);
        foreach(var arg in new[]{task,"--no-daemon","--console=plain"})start.ArgumentList.Add(arg);
        if(LowMemory)foreach(var arg in new[]{"--max-workers=2","--no-parallel","-Pkotlin.compiler.execution.strategy=in-process","-Dorg.gradle.jvmargs=-Xmx3g"})start.ArgumentList.Add(arg);
        if(Jdk.Length>0)start.Environment["JAVA_HOME"]=Jdk;
        if(Sdk.Length>0){start.Environment["ANDROID_HOME"]=Sdk;start.Environment["ANDROID_SDK_ROOT"]=Sdk;}
        var variants=new List<BuildVariant>();
        try
        {
            if(discover)
            {
                await File.WriteAllTextAsync(temp,Discovery,token);
                start.ArgumentList.Add("--init-script");start.ArgumentList.Add(temp);
            }
            await Execute(start,line=>{
                log(line);
                if(!line.StartsWith(Marker)||!discover)return;
                var v=JsonSerializer.Deserialize<BuildVariant>(line[Marker.Length..],JsonSerializerOptions.Web);
                if(v==null||!AndroidPackage.ValidPackage(v.ApplicationId)||!Regex.IsMatch(v.Name,@"\A[A-Za-z][A-Za-z0-9_]*\z")||variants.Any(x=>x.Name==v.Name))
                    throw new IOException("Gradle 返回了无效或重复的变体。");
                variants.Add(v);
            },token);
            if(discover&&variants.Count==0)throw new IOException("未读取到应用变体，请核对模块或手动填写。");
            return variants;
        }finally{if(discover)File.Delete(temp);}
    }
    public async Task VerifyApk(string apk,CancellationToken token)
    {
        string folder=Path.Combine(Sdk,"build-tools");
        var exe=Directory.EnumerateDirectories(folder).OrderDescending().Select(d=>Path.Combine(d,OperatingSystem.IsWindows()?"aapt2.exe":"aapt2")).FirstOrDefault(File.Exists)
            ??throw new IOException("Android SDK 缺少 aapt2，无法核对包名。");
        var start=new ProcessStartInfo(exe);foreach(var arg in new[]{"dump","badging",apk})start.ArgumentList.Add(arg);
        bool verified=false;
        await Execute(start,line=>{if(line.StartsWith("package: name='"+Package+"'"))verified=true;},token);
        if(!verified)throw new IOException("APK 实际包名与关联包名不符。");
    }
}
