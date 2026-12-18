using System.Diagnostics;
using System.Text;
using Avalonia;
using Avalonia.Controls;
using Avalonia.Layout;
using Avalonia.Media;
using Avalonia.Platform.Storage;
using Avalonia.Threading;
using LogcatMini.Core;
namespace LogcatMini.Desktop;
public sealed partial class MainWindow
{
    bool buildBusy;
    void OpenBuild(string package)
    {
        var win=Auxiliary("关联 Android 项目 · 编译并运行",860,780);
        var layout=new Grid{RowDefinitions=new RowDefinitions("Auto,*,Auto"),Margin=new Thickness(18)};
        var panel=new StackPanel{Spacing=8};var folder=Input("项目目录");var packageBox=Input("包名");
        var module=Input("模块，例如 app");var variant=Input("构建变体，例如 demoDebug");
        var jdk=Input("JDK Home，留空沿用系统设置");var sdk=Input("Android SDK 路径");
        var memory=new CheckBox{Content="节省内存",IsChecked=true};
        var target=new TextBlock{TextWrapping=TextWrapping.Wrap};var result=new TextBlock{TextWrapping=TextWrapping.Wrap};
        var branch=new TextBlock{TextTrimming=TextTrimming.CharacterEllipsis};
        var choices=new ComboBox{PlaceholderText="读取 Flavor 与构建变体",MinWidth=250,MaxWidth=470};
        var output=DocumentBox("",true);output.TextWrapping=TextWrapping.NoWrap;
        output.Margin=new Thickness(0,10);var select=Button("选择项目…",async()=>{
            try{var dir=(await win.StorageProvider.OpenFolderPickerAsync(new(){AllowMultiple=false})).FirstOrDefault()?.TryGetLocalPath();if(dir!=null){folder.Text=dir;await Branch();}}
            catch(Exception e){result.Text=e.Message;}});
        var shownDevice=ReadyDevice();var shownUser=CurrentUser;
        var project=prefs.Projects.GetValueOrDefault(package)??new LocalProject("",package);
        folder.Text=project.Root;packageBox.Text=project.Package;module.Text=project.Module;variant.Text=project.Variant;jdk.Text=project.Jdk;memory.IsChecked=project.LowMemory;
        sdk.Text=project.Sdk.Length>0?project.Sdk:Environment.GetEnvironmentVariable("ANDROID_HOME")??(adb!=null?Path.GetDirectoryName(Path.GetDirectoryName(adb.Path)):"");
        LocalProject Read()=>new(folder.Text?.Trim()??"",packageBox.Text?.Trim()??"",module.Text?.Trim().Trim(':')??"",variant.Text?.Trim()??"",jdk.Text?.Trim()??"",sdk.Text?.Trim()??"",memory.IsChecked==true);
        async Task Branch()
        {
            var root=Read().Root;
            try{var start=new ProcessStartInfo("git"){WorkingDirectory=root};foreach(var arg in new[]{"branch","--show-current"})start.ArgumentList.Add(arg);
                using var timeout=new CancellationTokenSource(5000);var name=await LocalProject.Execute(start,null,timeout.Token);
                if(Read().Root==root)branch.Text="分支 · "+name.Trim();}
            catch{branch.Text="未识别 Git 分支";}
        }
        void SaveBuild()
        {
            try{var item=Read();item.Validate();prefs.Projects[item.Package]=item;Save();RefreshAppList();result.Text="已关联 "+item.Package+" · "+item.Variant;}
            catch(Exception e){result.Text=e.Message;}
        }
        var log=new StringBuilder();bool dirty=false;
        void Line(string text){lock(log){log.AppendLine(text);if(log.Length>240000)log.Remove(0,log.Length-240000);dirty=true;}}
        void Flush(){lock(log){if(!dirty)return;output.Text=log.ToString();output.CaretIndex=output.Text.Length;dirty=false;}}
        var timer=new DispatcherTimer{Interval=TimeSpan.FromMilliseconds(300)};timer.Tick+=(_,_)=>Flush();timer.Start();
        CancellationTokenSource? build=null;
        async Task Run(bool discover)
        {
            if(buildBusy||installing){result.Text="已有构建或安装任务。";return;}
            var item=Read();var device=ReadyDevice();var key=SessionKey;var client=adb;
            if(!discover&&(client==null||device==null)){result.Text="请选择已授权的目标手机。";return;}
            if(!discover&&(shownDevice?.Serial!=device?.Serial||shownUser!=key.User))
            {
                shownDevice=device;shownUser=key.User;target.Text="目标手机 · "+device+" · 用户 "+key.User;
                result.Text="目标手机或用户已变化，请核对后再点击编译并运行。";return;
            }
            buildBusy=true;build=CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);build.CancelAfter(TimeSpan.FromMinutes(30));var ct=build.Token;
            string stage="检查项目";panel.IsEnabled=false;log.Clear();output.Text="";
            try
            {
                item.Validate(discover);
                if(!discover)SaveBuild();
                Directory.CreateDirectory(Preferences.DirectoryPath);
                var hash=Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(Encoding.UTF8.GetBytes(Path.GetFullPath(item.Root).TrimEnd(Path.DirectorySeparatorChar).ToUpperInvariant())));
                using var projectLock=new FileStream(Path.Combine(Preferences.DirectoryPath,hash+".lock"),FileMode.OpenOrCreate,FileAccess.ReadWrite,FileShare.None);
                stage=discover?"读取 Flavor":"构建 "+item.Variant;result.Text=stage;
                var variants=await item.Gradle(discover,Line,ct);
                if(discover){choices.ItemsSource=variants;choices.SelectedItem=variants.FirstOrDefault(v=>v.Name==item.Variant)??variants.FirstOrDefault(v=>v.BuildType=="debug");result.Text=$"发现 {variants.Count} 个变体。";return;}
                stage="核验 APK";result.Text=stage;var path=item.Artifact();
                string snapshot=Path.Combine(Path.GetTempPath(),"logcat-mini-"+Guid.NewGuid()+".apk");
                try
                {
                    File.Copy(path,snapshot);await item.VerifyApk(snapshot,ct);ct.ThrowIfCancellationRequested();
                    stage="安装";result.Text="正在安装到 "+device;installing=true;
                    try{await PhoneTools.Install(client!,key.Serial,snapshot,key.User,ct);}finally{installing=false;}
                }finally{File.Delete(snapshot);}
                var installedKey=(key.Serial,item.Package,key.User);
                if(activeSerial==key.Serial&&CurrentUser==key.User)
                {
                    await LoadPackages();
                    if(activeSerial==key.Serial&&CurrentUser==key.User)
                    {
                        SelectPackage(item.Package);if(!running&&packages.Any(p=>p.Id==item.Package))ToggleCapture();
                    }
                }
                RecordInstall(installedKey,item.Package+" · "+item.Variant);
                stage="启动应用";await PhoneTools.Launch(client!,key.Serial,item.Package,key.User,ct);
                string pid=(await client!.Device(key.Serial,["shell","pidof",item.Package],ct)).Trim();
                if(string.IsNullOrEmpty(pid))throw new IOException("启动后未检测到主进程。");
                result.Text="已安装并启动 · "+device+" · PID "+pid;
            }catch(Exception e){result.Text=stage+" · "+(ct.IsCancellationRequested?"已取消或超时":e.Message);}
            finally{Flush();buildBusy=false;panel.IsEnabled=true;build.Dispose();build=null;}
        }
        choices.SelectionChanged+=(_,_)=>{if(choices.SelectedItem is BuildVariant v){variant.Text=v.Name;packageBox.Text=v.ApplicationId;}};
        var row=new Grid{ColumnDefinitions=new ColumnDefinitions("*,Auto")};At(row,folder,0);At(row,select,0,1);
        target.Text="目标手机 · "+(ReadyDevice()?.ToString()??"未连接")+"   /   仅运行你信任的项目，读取变体也会执行 Gradle。";
        panel.Children.Add(target);panel.Children.Add(row);panel.Children.Add(branch);
        panel.Children.Add(Wrap(choices,Button("刷新 Flavor",()=>_=Run(true)),memory));
        var fields=new Grid{ColumnDefinitions=new ColumnDefinitions("2*,*,*"),RowDefinitions=new RowDefinitions("Auto,Auto")};
        At(fields,new TextBlock{Text="应用包名"},0);At(fields,new TextBlock{Text="模块"},0,1);At(fields,new TextBlock{Text="构建变体"},0,2);
        At(fields,packageBox,1);At(fields,module,1,1);At(fields,variant,1,2);
        panel.Children.Add(fields);panel.Children.Add(jdk);panel.Children.Add(sdk);
        panel.Children.Add(Wrap(Button("保存关联",SaveBuild),Button("编译并运行",()=>_=Run(false)),Button("解除关联",()=>{if(prefs.Projects.Remove(Read().Package)){Save();RefreshAppList();result.Text="已解除关联";}})));
        At(layout,panel,0);At(layout,output,1);
        var foot=new StackPanel{Spacing=7};foot.Children.Add(result);foot.Children.Add(Wrap(Button("取消任务",()=>build?.Cancel()),Button("复制输出",()=>_=Copy(output.Text??"")),Button("导出输出",async()=>{
            try{var file=await win.StorageProvider.SaveFilePickerAsync(new(){SuggestedFileName="gradle-output.txt"});if(file?.TryGetLocalPath() is {} path)await File.WriteAllTextAsync(path,output.Text??"");}catch(Exception e){result.Text=e.Message;}})));
        At(layout,foot,2);win.Content=layout;win.Closing+=(_,e)=>{if(build!=null&&installing){e.Cancel=true;return;}build?.Cancel();};win.Closed+=(_,_)=>timer.Stop();win.Show(this);
        if(project.Root.Length>0)_=Branch();
    }
}
