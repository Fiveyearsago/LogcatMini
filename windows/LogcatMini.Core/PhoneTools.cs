using System.Diagnostics;
using System.Text.Json;
using System.Text.RegularExpressions;
namespace LogcatMini.Core;

public sealed record AdvertisingId(string Id,bool Limited,DateTime Retrieved,bool Stale=false);
public static class PhoneTools
{
    public static ProcessStartInfo Mirror(string runtime,string adb,AndroidDevice target,bool manual,bool keyboard)
    {
        var info=new ProcessStartInfo(runtime){UseShellExecute=false,CreateNoWindow=true,RedirectStandardOutput=true,RedirectStandardError=true};
        foreach(string a in new[]{"--serial",target.Serial,"--window-title=Logcat Mini · "+target.Name+" · "+target.Serial,
            "--no-audio","--max-size=1280","--max-fps=30","--window-height=760"})info.ArgumentList.Add(a);
        if(manual)info.ArgumentList.Add("--no-clipboard-autosync");
        if(keyboard)info.ArgumentList.Add("--keyboard=uhid");
        info.Environment["ADB"]=adb;
        string server=Path.Combine(Path.GetDirectoryName(runtime)!,"scrcpy-server");
        if(File.Exists(server))info.Environment["SCRCPY_SERVER_PATH"]=server;
        return info;
    }
    public static async Task<string> Basics(AdbClient adb,AndroidDevice phone,CancellationToken token)
    {
        string raw=await adb.Device(phone.Serial,["shell","getprop"],token);
        var properties=new Dictionary<string,string>();
        foreach(string line in raw.Split('\n'))
        {
            var m=Regex.Match(line.Trim(),@"^\[([^\]]+)\]: \[(.*)\]$");
            if(m.Success)properties[m.Groups[1].Value]=m.Groups[2].Value;
        }
        string Value(string name)=>properties.GetValueOrDefault("ro."+name,"—");
        string id=(await adb.Device(phone.Serial,["shell","settings","--user","current","get","secure","android_id"],token)).Trim();
        if(!Regex.IsMatch(id,@"\A[a-fA-F0-9]{16}\z"))id="不可用";
        return $"名称    {phone.Name}\n序列号    {phone.Serial}\n型号    {Value("product.manufacturer")}  {Value("product.model")}\n"+
            $"Android    {Value("build.version.release")}   /   API {Value("build.version.sdk")}\n系统版本    {Value("build.display.id")}\n"+
            $"安全补丁    {Value("build.version.security_patch")}\nAndroid ID（当前用户的 ADB Shell 值）    {id}";
    }
    const string Helper="com.songran.logcatmini.deviceinfo";
    public static AdvertisingId ParseId(string output)
    {
        const string marker="INSTRUMENTATION_RESULT: logcatMiniInfo=";
        string line=output.Split('\n').FirstOrDefault(l=>l.StartsWith(marker))??throw new IOException("设备信息助手没有返回结果。");
        using var doc=JsonDocument.Parse(line[marker.Length..]);var x=doc.RootElement;
        string? status=x.GetProperty("status").GetString();
        if(status=="missing_play_services")throw new IOException("没有可用的 Google Play 服务。");
        if(x.GetProperty("schema").GetInt32()!=1||status is not ("available" or "zero")||
           !x.TryGetProperty("permissionGranted",out var p)||p.ValueKind!=JsonValueKind.True||!Guid.TryParseExact(x.GetProperty("gaid").GetString(),"D",out var id)||
           (id==Guid.Empty)!=(status=="zero"))throw new IOException("GAID 无效，请检查权限及 Google Play 服务。");
        return new(id.ToString(),x.TryGetProperty("limitAdTracking",out var limit)&&limit.ValueKind==JsonValueKind.True,DateTime.Now);
    }
    public static async Task<AdvertisingId> ReadId(AdbClient adb,string serial,CancellationToken token)
    {
        string user=(await adb.Device(serial,["shell","am","get-current-user"],token)).Trim();
        if(user.Length==0||!user.All(char.IsAsciiDigit))throw new IOException("无法确认当前用户。");
        string list=await adb.Device(serial,["shell","pm","list","packages","--show-versioncode","--user",user,Helper],token);
        if(!list.Split('\n',StringSplitOptions.TrimEntries).Contains("package:"+Helper+" versionCode:1"))
            await Install(adb,serial,Path.Combine(AppContext.BaseDirectory,"DeviceInfo.apk"),user,token);
        return ParseId(await adb.Device(serial,["shell","am","instrument","--user",user,"-w","-r",Helper+"/.DeviceInfoReader"],token,30));
    }
    public static async Task Install(AdbClient adb,string serial,string path,string user,CancellationToken token)
    {
        if(!File.Exists(path)||!path.EndsWith(".apk",StringComparison.OrdinalIgnoreCase)||user.Length==0||!user.All(char.IsAsciiDigit))
            throw new IOException("请选择单个 APK 并确认 Android 用户。");
        string result=await adb.Device(serial,["install","-r","--user",user,Path.GetFullPath(path)],token,180);
        if(!result.Split('\n',StringSplitOptions.TrimEntries).Contains("Success"))throw new IOException("安装失败 · "+result.Trim());
    }
    public static async Task Launch(AdbClient adb,string serial,string package,string user,CancellationToken token)
    {
        if(!AndroidPackage.ValidPackage(package)||user.Length==0||!user.All(char.IsAsciiDigit))throw new IOException("无效的应用或用户。");
        if((await adb.Device(serial,["shell","am","get-current-user"],token)).Trim()!=user)throw new IOException("手机用户已更改。");
        string[] main=["--user",user,"-a","android.intent.action.MAIN","-c","android.intent.category.LAUNCHER"];
        var result=await adb.Device(serial,["shell","cmd","package","resolve-activity","--brief",..main,package],token);
        string component=result.Split('\n',StringSplitOptions.TrimEntries).FirstOrDefault(s=>s.StartsWith(package+"/")&&Regex.IsMatch(s,@"\A[A-Za-z0-9_.]+/[A-Za-z0-9_.]+\z"))??throw new IOException("没有找到应用的桌面入口。");
        string start=await adb.Device(serial,["shell","am","start","-W",..main,"-n",component],token,40);
        if(!start.Contains("Status: ok"))throw new IOException("未能确认应用启动，请检查手机。");
    }
}
