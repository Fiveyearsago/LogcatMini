using System.Diagnostics;
using System.Reflection;
using Avalonia;
using Avalonia.Controls;
using Avalonia.Layout;
using Avalonia.Media;
using Avalonia.Platform.Storage;
using LogcatMini.Core;
namespace LogcatMini.Desktop;

public sealed partial class MainWindow
{
    readonly Button mirrorButton=new();
    Process? mirror;
    bool installing;
    AndroidDevice Aliased(AndroidDevice d)=>prefs.Aliases.TryGetValue(d.Serial,out var name)?d with {Name=name}:d;
    AndroidDevice? ReadyDevice()=>devices.SelectedItem is AndroidDevice{Ready:true} target&&target.Serial==activeSerial&&adb!=null?target:null;
    void DeviceMenu()
    {
        var menu=new ContextMenu();var device=ReadyDevice();
        Item(menu,"设置设备别名…",()=>EditAlias(device!),device!=null);
        Item(menu,"设备信息与 GAID…",()=>DeviceInfo(device!),device!=null);
        Item(menu,"安装 APK…",()=>_=InstallFile(),device!=null&&!installing);
        Item(menu,"唤醒屏幕",()=>_=Wake(device!),device!=null);
        if(device!=null)
        {
            void Toggle(HashSet<string> set){if(!set.Add(device.Serial))set.Remove(device.Serial);Save();if(mirror!=null){StopMirror();ToggleMirror();}}
            Item(menu,(prefs.ManualClipboard.Contains(device.Serial)?"✓  ":"")+"关闭投屏剪贴板自动同步",()=>Toggle(prefs.ManualClipboard));
            Item(menu,(prefs.PhysicalKeyboard.Contains(device.Serial)?"✓  ":"")+"模拟实体键盘（UHID）",()=>Toggle(prefs.PhysicalKeyboard));
        }
        Item(menu,"投屏操作说明",()=>Info("投屏操作","投屏在独立窗口中打开。鼠标点击、长按、拖动、滚动，右键返回，中键回到主屏幕。\n\n默认自动同步剪贴板。关闭后可用 Alt+C / Alt+V 手动复制、粘贴。切换选项会重新连接投屏。\n\n按需启用 UHID，手机对实体键盘的设置决定是否收起软键盘。拖入本程序主窗口安装 APK，并保留安装标记。"));
        menu.Open(deviceTools);
    }
    void DeveloperMenu()
    {
        var menu=new ContextMenu();bool ready=ReadyDevice()!=null;
        Item(menu,"项目验证…",()=>OpenProject(prefs.Package),ready);
        Item(menu,"关联项目 / 编译运行…",()=>OpenBuild(prefs.Package));
        Item(menu,"模拟请求与历史…",()=>OpenReplay(selected));
        Item(menu,"应用与跳板机…",()=>OpenBastion(prefs.Package));
        Item(menu,"安装 APK…",()=>_=InstallFile(),ready&&!installing);
        Item(menu,"设备信息与 GAID…",()=>{if(ReadyDevice() is {} d)DeviceInfo(d);},ready);
        menu.Open(toolsButton);
    }
    ContextMenu AppMenu(string id)
    {
        var menu=new ContextMenu();
        Item(menu,"项目验证…",()=>OpenProject(id),packages.Any(p=>p.Id==id));
        Item(menu,"关联项目 / 编译运行…",()=>OpenBuild(id));
        Item(menu,"添加到跳板机…",()=>OpenBastion(id));Item(menu,"复制包名",()=>_=Copy(id));return menu;
    }
    void Info(string title,string text)
    {
        var win=Auxiliary(title,600,390);
        win.Content=new ScrollViewer{Content=new SelectableTextBlock{Text=text,TextWrapping=TextWrapping.Wrap,Margin=new Thickness(24),LineHeight=24}};
        win.Show(this);
    }
    void About()
    {
        var time=typeof(MainWindow).Assembly.GetCustomAttributes<AssemblyMetadataAttribute>().FirstOrDefault(a=>a.Key=="BuildTimeUtc")?.Value;
        Info("关于 Logcat Mini",$"Logcat Mini   {AppVersion}   ·   Windows x64\n构建时间   {time??"未记录"} UTC\n\n日志保留在本次运行内。设置、媒体索引与手动保存的请求位于\n{Preferences.DirectoryPath}\n\n第三方许可见应用目录下的 licenses。");
    }
    void EditAlias(AndroidDevice device)
    {
        var win=Auxiliary("设备别名",520,250);win.MinHeight=200;
        var input=Input("留空恢复设备原名");input.Text=prefs.Aliases.GetValueOrDefault(device.Serial,"");input.MaxLength=48;
        var content=new StackPanel{Spacing=14,Margin=new Thickness(18)};
        content.Children.Add(new TextBlock{Text=device.Serial});content.Children.Add(input);
        content.Children.Add(Button("保存",async()=>{string value=input.Text?.Trim()??"";if(value.Length==0)prefs.Aliases.Remove(device.Serial);else prefs.Aliases[device.Serial]=value;Save();win.Close();await RefreshDevices();}));
        win.Content=content;win.Show(this);
    }
    async Task Wake(AndroidDevice device)
    {
        try{if(adb!=null)await adb.Device(device.Serial,["shell","input","keyevent","KEYCODE_WAKEUP"],lifetime.Token);}
        catch(Exception e){SetStatus(e.Message);}
    }
    void StopMirror()
    {
        if(mirror==null)return;
        var old=mirror;mirror=null;mirrorButton.Content="手机投屏";
        try{if(!old.HasExited)old.Kill(false);}catch(Exception e){SetStatus(e.Message);}
    }
    async void ToggleMirror()
    {
        if(mirror!=null){StopMirror();return;}
        if(ReadyDevice() is not {} device||adb==null){SetStatus("请先选择已授权的手机。");return;}
        string? runtime=ScreenRecording.Locate(prefs.RecorderPath);
        if(runtime==null){SetStatus("请在设置中指定 scrcpy。");return;}
        using var process=new Process{StartInfo=PhoneTools.Mirror(runtime,adb.Path,device,prefs.ManualClipboard.Contains(device.Serial),prefs.PhysicalKeyboard.Contains(device.Serial))};
        try
        {
            process.Start();mirror=process;mirrorButton.Content="关闭投屏";
            var output=process.StandardOutput.ReadToEndAsync();var error=process.StandardError.ReadToEndAsync();
            SetStatus("正在投屏 · "+device+" · 右键返回，Alt+V 粘贴");
            await process.WaitForExitAsync();var diagnostic=(await error+"\n"+await output).Trim();
            if(mirror==process)SetStatus(process.ExitCode==0?"投屏已结束":"投屏失败 · "+diagnostic);
        }catch(Exception e){SetStatus("投屏失败 · "+e.Message);}
        finally{if(mirror==process){mirror=null;mirrorButton.Content="手机投屏";}}
    }
    async void DeviceInfo(AndroidDevice device)
    {
        if(adb==null)return;var client=adb;var win=Auxiliary("设备信息与 GAID",710,550);
        var body=new StackPanel{Spacing=14,Margin=new Thickness(20)};var basic=DocumentBox("正在读取设备信息…",true);basic.Height=200;
        var text=DocumentBox("",true);var statusLine=new TextBlock{TextWrapping=TextWrapping.Wrap};
        var cancel=CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        void Display()
        {
            text.Text=prefs.AdvertisingIds.TryGetValue(device.Serial,out var result)?
                $"GAID   {result.Id}\n{result.Retrieved:yyyy-MM-dd HH:mm:ss}   ·   {(result.Limited?"已限制跟踪":"未报告限制")}{(result.Stale?"   ·   请刷新":"")}{(result.Id==Guid.Empty.ToString()?"   ·   全零，不可用":"")}":"未读取 GAID";
        }
        void Actions(bool read)
        {
            _=Run();
            async Task Run()
            {
                try
                {
                    if(read)
                    {
                        if(!await Confirm("读取 GAID","将在 "+device+" 上按需安装随附的设备信息助手，通过 Google Play 服务读取广告 ID，并在本机保存结果。",win,"读取"))return;
                        prefs.AdvertisingIds[device.Serial]=await PhoneTools.ReadId(client,device.Serial,cancel.Token);
                        statusLine.Text="读取完成";
                    }
                    else
                    {
                        bool launched=false;
                        foreach(string action in new[]{"com.google.android.gms.adsidentity.ACTION_ADS_IDENTITY_SETTINGS","com.google.android.gms.settings.ADS_PRIVACY"})
                        {
                            var output=await client.Device(device.Serial,["shell","am","start","--user","current","-a",action,"-p","com.google.android.gms"],cancel.Token);
                            if(!output.Contains("Error",StringComparison.OrdinalIgnoreCase)){launched=true;break;}
                        }
                        if(!launched)throw new IOException("请在手机的 Google 设置中查看广告 ID。");
                        if(prefs.AdvertisingIds.TryGetValue(device.Serial,out var old))prefs.AdvertisingIds[device.Serial]=old with {Stale=true};
                        statusLine.Text="请在手机确认，完成后重新读取。";
                    }
                    Save();Display();
                }catch(Exception e){statusLine.Text=e.Message;}
            }
        }
        body.Children.Add(basic);body.Children.Add(text);Display();
        body.Children.Add(Wrap(Button("读取 / 刷新 GAID",()=>Actions(true)),Button("打开手机广告 ID 设置",()=>Actions(false)),Button("复制设备信息",()=>_=Copy(basic.Text??""))));body.Children.Add(statusLine);
        win.Content=new ScrollViewer{Content=body};win.Closed+=(_,_)=>{cancel.Cancel();cancel.Dispose();};
        win.Show(this);try{basic.Text=await PhoneTools.Basics(client,device,cancel.Token);}catch(Exception e){basic.Text=e.Message;}
    }
    async Task InstallFile(string? path=null)
    {
        if(installing||buildBusy){SetStatus("已有构建或安装任务。");return;}
        if(ReadyDevice() is not {} device||adb==null){SetStatus("请先连接并授权 Android 手机。");return;}
        var client=adb;var key=SessionKey;
        try
        {
            if(path==null)path=(await StorageProvider.OpenFilePickerAsync(new(){Title="选择 APK",AllowMultiple=false,FileTypeFilter=[new("Android APK"){Patterns=["*.apk"]}]})).FirstOrDefault()?.TryGetLocalPath();
            if(path==null||!await Confirm("安装 APK",$"将 {Path.GetFileName(path)} 安装到 {device}，用户 {key.User}。\n覆盖已有版本时保留应用数据，不会自动卸载或启动应用。",accept:"安装"))return;
            if(installing||buildBusy)return;
            installing=true;SetStatus("正在安装到 "+device);
            try
            {
                await PhoneTools.Install(client,key.Serial,path,key.User,lifetime.Token);
                RecordInstall(key,Path.GetFileName(path));
                if(activeSerial==key.Serial)await LoadPackages();
                SetStatus("安装成功 · "+device+" · "+Path.GetFileName(path));
            }finally{installing=false;}
        }catch(Exception e){SetStatus("安装失败 · "+e.Message);}
    }
    void RecordInstall((string Serial,string Package,string User) key,string label)
    {
        var target=key==SessionKey?buffer:sessions.GetValueOrDefault(key);
        if(target!=null)target.Installation=(Interlocked.Read(ref nextId)+1,$"{DateTime.Now:HH:mm:ss} · {label}");
    }
}
