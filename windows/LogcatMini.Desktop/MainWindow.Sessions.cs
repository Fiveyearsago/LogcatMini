using Avalonia;
using Avalonia.Controls;
using Avalonia.Layout;
using Avalonia.Media;
using LogcatMini.Core;
namespace LogcatMini.Desktop;

public sealed partial class MainWindow
{
    readonly Dictionary<string,string> deviceUsers=[];
    string CurrentUser=>deviceUsers.GetValueOrDefault(activeSerial,"0");
    static string SessionLabel((string Serial,string Package,string User) key)=>$"{key.Serial}  ·  用户 {key.User}  ·  {(key.Package.Length>0?key.Package:"全部应用")}";
    void StoreSession()
    {
        StopCapture();
        if(activeSerial.Length>0){sessions[SessionKey]=buffer;prefs.DevicePackages[activeSerial]=prefs.Package;}
    }
    void RestoreSession()
    {
        buffer=sessions.Remove(SessionKey,out var existing)?existing:new LogBuffer(prefs.MergeRules);
        paused=false;frozen=null;ResetScope();logs.Clear();CloseDetail();Refilter();RefreshAppList();
    }
    async Task<bool> Confirm(string title,string message,Window? owner=null,string accept="确认")
    {
        var dialog=Auxiliary(title,540,265);dialog.MinHeight=200;
        var body=new Grid{Margin=new Thickness(20),RowDefinitions=new RowDefinitions("*,Auto")};
        At(body,new ScrollViewer{Content=new TextBlock{Text=message,TextWrapping=TextWrapping.Wrap,LineHeight=23}},0);
        var actions=Horizontal(Button("取消",()=>dialog.Close(false)),Button(accept,()=>dialog.Close(true)));actions.HorizontalAlignment=HorizontalAlignment.Right;
        At(body,actions,1);dialog.Content=body;return await dialog.ShowDialog<bool>(owner??this);
    }
    void OpenSessions()
    {
        var window=Auxiliary("管理会话缓存",790,510);
        var grid=new Grid{RowDefinitions=new RowDefinitions("Auto,*,Auto"),Margin=new Thickness(16)};
        var list=new ListBox();var explanation=new TextBlock{Text="估算原始文本及记录开销，退出后自动释放。释放前可先导出。",Margin=new Thickness(0,0,0,12)};
        void Refresh()
        {
            list.ItemsSource=sessions.Append(new(SessionKey,buffer)).Select(pair=>new ListBoxItem{
                Content=$"{(pair.Value==buffer?"当前 · ":"")}{SessionLabel(pair.Key)}\n{pair.Value.Entries.Count:N0} 条  ·  约 {pair.Value.EstimatedBytes/1048576d:N2} MiB",Tag=pair.Key}).ToList();
        }
        LogBuffer? Lookup((string Serial,string Package,string User) key)=>key==SessionKey?buffer:sessions.GetValueOrDefault(key);
        async void Release()
        {
            if(list.SelectedItem is not ListBoxItem{Tag:ValueTuple<string,string,string> key}||Lookup(key) is not {} target)return;
            if(!await Confirm("释放会话缓存","将永久清除本次启动内的以下日志，正在进行的采集将继续。\n"+SessionLabel(key),window,"释放"))return;
            if(Lookup(key)!=target){Refresh();return;}
            if(target==buffer)Clear();else sessions.Remove(key);
            Refresh();
        }
        void SaveSession(){if(list.SelectedItem is ListBoxItem{Tag:ValueTuple<string,string,string> key}&&Lookup(key) is {} b)_=ExportRows(b.Entries.ToArray(),key:key,mask:false);}
        At(grid,explanation,0);At(grid,list,1);At(grid,Wrap(Button("导出会话…",SaveSession),Button("释放…",Release),Button("刷新",Refresh)),2);
        Refresh();window.Content=grid;window.Show(this);
    }
    Window? ruleWindow;
    void RuleEditor()
    {
        if(ruleWindow!=null){ruleWindow.Activate();return;}
        var window=ruleWindow=Auxiliary("日志合并规则",820,730);
        var stack=new StackPanel{Spacing=10,Margin=new Thickness(18)};
        var rules=prefs.MergeRules.ToList();var list=new ListBox{Height=115,ItemsSource=rules.ToArray()};
        var name=Input("规则名称");var pattern=Input("分段模板或命名捕获正则");var tag=Input("Tag 包含，留空不限");
        var seconds=new NumericUpDown{Minimum=.1m,Maximum=30,Increment=.1m,Value=2,Width=116};
        var enabled=new CheckBox{Content="启用",IsChecked=true};var json=new CheckBox{Content="要求完整 JSON"};var advanced=new CheckBox{Content="正则"};
        var sample=DocumentBox("request=abc [1/2] {\"ok\":\nrequest=abc [2/2] true}");var output=DocumentBox("",true);
        void Edit(MergeRule r){name.Text=r.Name;pattern.Text=r.Pattern;tag.Text=r.Tag;seconds.Value=(decimal)r.Seconds;enabled.IsChecked=r.Enabled;json.IsChecked=r.RequireJson;advanced.IsChecked=r.IsRegex;}
        void Add(){list.SelectedIndex=-1;Edit(new("自定义分段","request={key} [{index}/{total}] {body}"));}
        MergeRule Current()
        {
            var rule=new MergeRule(name.Text?.Trim()??"",pattern.Text??"",advanced.IsChecked==true,tag.Text??"",(double)(seconds.Value??2),json.IsChecked==true,enabled.IsChecked==true);
            rule.Compile();return rule;
        }
        void Reload(int i){list.ItemsSource=rules.ToArray();list.SelectedIndex=i;if(i<0)Add();}
        void Move(int d){int i=list.SelectedIndex,j=i+d;if(i<0||j<0||j>=rules.Count)return;(rules[i],rules[j])=(rules[j],rules[i]);Reload(j);}
        void Preview()
        {
            try
            {
                var rule=Current();var test=new LogBuffer([rule with {Enabled=true}]);
                test.Append((sample.Text??"").Replace("\r","").Split('\n').Select((line,i)=>LogParser.Parse(line,i+1)??new(i+1,"12-16","12:00:00.000","1","1",Level.Debug,rule.Tag,line,line)));
                output.Text=string.Join("\n",test.Entries.Select(r=>$"{r.Parts} 段  ·  {r.Message}"));
            }catch(Exception e){output.Text=e.Message;}
        }
        bool Commit()
        {
            try{var rule=Current();int i=list.SelectedIndex;if(i<0){rules.Add(rule);i=rules.Count-1;}else rules[i]=rule;Reload(i);return true;}
            catch(Exception e){output.Text=e.Message;return false;}
        }
        list.SelectionChanged+=(_,_)=>{if(list.SelectedItem is MergeRule r)Edit(r);};
        stack.Children.Add(new TextBlock{Text="按列表顺序优先匹配，自定义规则之后再尝试内置规则。最多 256 段、2 MiB。",TextWrapping=TextWrapping.Wrap});
        stack.Children.Add(list);stack.Children.Add(Wrap(Button("新建",Add),Button("上移",()=>Move(-1)),Button("下移",()=>Move(1)),
            Button("删除",()=>{int i=list.SelectedIndex;if(i>=0){rules.RemoveAt(i);Reload(Math.Min(i,rules.Count-1));}})));
        stack.Children.Add(name);stack.Children.Add(pattern);stack.Children.Add(tag);
        stack.Children.Add(Wrap(enabled,advanced,json,new TextBlock{Text="跨度（秒）",VerticalAlignment=VerticalAlignment.Center},seconds));
        stack.Children.Add(new TextBlock{Text="模板含 {key}、{index}、{total}、{body}，正则用同名组，可另设 prefix。下方每行一段。",TextWrapping=TextWrapping.Wrap});
        stack.Children.Add(sample);stack.Children.Add(output);
        stack.Children.Add(Wrap(Button("预览",Preview),Button("加入 / 更新列表",()=>Commit()),Button("保存当前规则并应用",()=>{if(Commit())Apply();}),Button("仅应用列表",Apply)));
        void Apply()
        {
            ReturnToFilters();prefs.MergeRules=rules;Save();
            foreach(var key in sessions.Keys.ToArray())sessions[key]=sessions[key].Rebuilt(rules);
            if(paused)frozen=buffer.Rebuilt(rules,frozenCount).Entries;
            buffer=buffer.Rebuilt(rules);logs.Clear();CloseDetail();Refilter();window.Close();SetStatus("合并规则已应用到当前及缓存会话。");
        }
        if(rules.Count>0)list.SelectedIndex=0;else Add();
        window.Closed+=(_,_)=>ruleWindow=null;window.Content=new ScrollViewer{Content=stack};window.Show(this);
    }
}
