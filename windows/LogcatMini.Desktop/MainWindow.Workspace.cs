using Avalonia;
using Avalonia.Controls;
using Avalonia.Input;
using Avalonia.Layout;
using Avalonia.Media;
using Avalonia.Platform.Storage;
using Avalonia.Threading;
using LogcatMini.Core;
namespace LogcatMini.Desktop;

public sealed partial class MainWindow
{
    static readonly string AppVersion=typeof(MainWindow).Assembly.GetName().Version!.ToString(3);
    readonly Button more=new(),scopeMenu=new(),toolsButton=new(),errors=new(),stopExport=new(),deviceTools=new();
    readonly TextBlock scopeTitle=new(){TextTrimming=TextTrimming.CharacterEllipsis,VerticalAlignment=VerticalAlignment.Center};
    readonly TextBlock emptyTip=new(){IsHitTestVisible=false,TextWrapping=TextWrapping.Wrap,HorizontalAlignment=HorizontalAlignment.Center,
        VerticalAlignment=VerticalAlignment.Center,Opacity=.74,MaxWidth=580,Margin=new Thickness(12),TextAlignment=TextAlignment.Center};
    readonly Grid scopeBar=new(){ColumnDefinitions=new ColumnDefinitions("*,Auto"),Margin=new Thickness(16,0,16,5),IsVisible=false};
    readonly Button backToFilter=new(),clearMarker=new(),clearTags=new(),extend=new(),exportScope=new();
    readonly HashSet<string> excludedTags=[];
    string? onlyTag;
    int frozenCount,batchSize=2000;
    List<LogRecord>? scope,contextRows;
    string scopeLabel="";
    int contextIndex,contextRadius;
    (LogRecord? Selected,long[] Ids,Vector Offset,bool Follow) returnState;
    CancellationTokenSource? exportCancellation;
    readonly CancellationTokenSource lifetime=new();
    List<LogRecord> BaseRows=>frozen??buffer.Entries;
    List<LogRecord> Round()=>BaseRows.Where(r=>LogAnalysis.Since(r,buffer.StartId)).ToList();
    List<LogRecord> FilteredRows()
    {
        var filter=new LogFilter((Level)Math.Max(0,level.SelectedIndex),filterQuery.Text??"",onlyTag==null?tagQuery.Text??"":"",regex.IsChecked==true);
        return BaseRows.Where(r=>LogAnalysis.Since(r,buffer.StartId)&&(onlyTag==null||onlyTag==r.Tag)&&!excludedTags.Contains(r.Tag)&&filter.Matches(r)).ToList();
    }
    Control BuildScopeBar()
    {
        Setup(backToFilter,"返回筛选",ReturnToFilters);Setup(clearMarker,"显示此前日志",()=>MarkStart(null));
        Setup(clearTags,"撤销 Tag",ResetTag);Setup(extend,"扩大范围",()=>{contextRadius+=20;ShowContext();});
        Setup(exportScope,"导出片段",()=>_=Export(true));
        At(scopeBar,scopeTitle,0);At(scopeBar,Horizontal(extend,exportScope,backToFilter,clearTags,clearMarker),0,1);return scopeBar;
    }
    void UpdateWorkspaceLabels()
    {
        int visible=filtered.Count(r=>r.Level>=Level.Error),total=buffer.ErrorCount;
        errors.Content=$"错误  {visible:N0} / {total:N0}";
        ToolTip.SetTip(errors,visible==0?"打开首条缓存错误的前后文":"当前列表 / 会话全部，点击跳转");
        counter.Text=$"{filtered.Count:N0} 匹配 · {buffer.Entries.Count:N0} 缓存"+
            (paused?$" · 暂停后收到 {Math.Max(0,buffer.Originals.Count-frozenCount):N0}":"")+
            (!pending.IsEmpty?$" · 待处理 {pending.Count:N0}":"");
        var last=buffer.Originals.LastOrDefault()?.ReceivedAt;
        string uid=packages.FirstOrDefault(p=>p.Id==prefs.Package)?.Uid??"—";
        if(lastUidCheck!=default&&running)uid+=" · 最近核验 "+lastUidCheck.ToLocalTime().ToString("HH:mm:ss");
        emptyTip.IsVisible=filtered.Count==0;
        emptyTip.Text=(offline?"只读日志":paused?"已暂停滚动":running?"正在采集 · UID "+uid:"未在采集")+
            (last>default(DateTime)?$" · 最近收到 {last.Value.ToLocalTime():HH:mm:ss}":"")+"\n"+
            (BaseRows.Count>0?$"缓存中有 {BaseRows.Count:N0} 条记录，当前条件无匹配。可在「日志工具」临时查看全部。":offline?"文件没有日志。":"选择已授权的设备与应用后开始采集，或按 Ctrl+O 打开日志。");
        var labels=new List<string>();
        if(scope!=null)labels.Add(scopeLabel+" · 快照");
        bool edit=scope==null;
        filterQuery.IsEnabled=tagQuery.IsEnabled=level.IsEnabled=regex.IsEnabled=filterHistory.IsEnabled=edit;
        if(onlyTag!=null)labels.Add("只看 "+onlyTag);
        if(excludedTags.Count>0)labels.Add("排除 "+string.Join("、",excludedTags));
        if(buffer.StartId!=null)
        {
            labels.Add("已标记本轮");
            if(selected!=null&&BaseRows.FirstOrDefault(r=>LogAnalysis.Since(r,buffer.StartId)) is {} first)
                labels.Add("距起点 "+LogAnalysis.Elapsed(first,selected));
        }
        if(logs.Selection.Count==2)
        {
            var pair=SelectedRows();if(pair.Length==2)labels.Add("两行间隔 "+LogAnalysis.Elapsed(pair[0],pair[1]));
        }
        scopeTitle.Text=string.Join("  ·  ",labels);ToolTip.SetTip(scopeTitle,scopeTitle.Text);
        clearTags.IsVisible=onlyTag!=null||excludedTags.Count>0;clearMarker.IsVisible=buffer.StartId!=null;
        backToFilter.IsVisible=exportScope.IsVisible=scope!=null;extend.IsVisible=contextRows!=null&&scope?.Count<contextRows.Count;
        scopeBar.IsVisible=labels.Count>0;
    }
    LogRecord[] SelectedRows()=>filtered.Where(r=>logs.Selection.Contains(r.Id)).ToArray();
    void ResetScope()
    {
        scope=contextRows=null;onlyTag=null;excludedTags.Clear();returnState=default;frozenCount=0;
    }
    void ShowScope(List<LogRecord> entries,string label,long? focus=null)
    {
        if(scope==null)returnState=(selected,logs.Selection.ToArray(),logScroll.Offset,follow);
        scope=entries;scopeLabel=label;follow=false;logs.Selection.Clear();logs.Selected=null;
        if(selected!=null&&!entries.Any(r=>r.Id==selected.Id))CloseDetail();
        Refilter();if(focus!=null)logs.Reveal(entries.FindIndex(r=>LogAnalysis.Contains(r,focus.Value)));
        else logScroll.Offset=default;
    }
    void ReturnToFilters()
    {
        if(scope==null)return;
        var saved=returnState;scope=contextRows=null;returnState=default;follow=saved.Follow;
        logs.Selection=saved.Ids.ToHashSet();logs.Selected=saved.Selected?.Id;
        if(saved.Selected!=null)Pick(saved.Selected);else CloseDetail();
        Refilter();if(!follow)logScroll.Offset=saved.Offset;
    }
    void ContextAround(LogRecord? row)
    {
        if(row==null)return;
        var snapshot=BaseRows.ToList();int index=snapshot.FindIndex(r=>LogAnalysis.Contains(r,row.Id));
        if(index<0){SetStatus("当前缓存中已找不到这条记录。");return;}
        contextRows=snapshot;contextIndex=index;contextRadius=20;ShowContext();
    }
    void ShowContext()
    {
        if(contextRows==null)return;
        int start=Math.Max(0,contextIndex-contextRadius),end=Math.Min(contextRows.Count,contextIndex+contextRadius+1);
        ShowScope(contextRows.GetRange(start,end-start),$"前后各 {contextRadius} 条，含被筛掉的日志",contextRows[contextIndex].Id);
    }
    void TraceSelected()
    {
        if(selected==null||LogAnalysis.Trace(selected) is not {} id){SetStatus("未找到唯一完整的 trace_id，可查看前后文。");return;}
        var matches=Round().Where(r=>LogAnalysis.Trace(r)==id).ToList();
        if(matches.Count==0){SetStatus("本轮没有该请求，请检查起点。");return;}
        contextRows=null;ShowScope(matches,"trace_id = "+id,selected.Id);
    }
    void MarkStart(long? id)
    {
        ReturnToFilters();buffer.StartId=id;Refilter();
    }
    void SetTag(string tag,bool exclude)
    {
        ReturnToFilters();
        if(exclude){if(onlyTag==tag)onlyTag=null;excludedTags.Add(tag);}
        else{onlyTag=tag;excludedTags.Remove(tag);}
        Refilter();
    }
    void ResetTag(){ReturnToFilters();onlyTag=null;excludedTags.Clear();Refilter();}
    void JumpError(int direction)
    {
        int start=filtered.FindIndex(r=>r.Id==logs.Selected);
        if(start<0&&direction<0)start=0;
        for(int n=1;n<=filtered.Count;n++)
        {
            int i=(start+direction*n+filtered.Count)%filtered.Count;
            if(filtered[i].Level>=Level.Error){follow=false;logs.Reveal(i);return;}
        }
        if(BaseRows.FirstOrDefault(r=>r.Level>=Level.Error) is {} error)ContextAround(error);
        else SetStatus(paused?"暂停范围内没有错误，恢复滚动后再试。":"缓存中没有错误。");
    }
    static void Item(ContextMenu menu,string title,Action action,bool enabled=true)
    {
        var item=new MenuItem{Header=title,IsEnabled=enabled};item.Click+=(_,_)=>action();menu.Items.Add(item);
    }
    void FillRowMenu(ContextMenu menu)
    {
        menu.Items.Clear();var row=selected;if(row==null)return;
        Item(menu,"查看前后文",()=>ContextAround(row));Item(menu,"只看同一请求",TraceSelected,LogAnalysis.Trace(row)!=null);
        Item(menu,"从这里开始",()=>MarkStart(row.Id));
        Item(menu,"只看此 Tag",()=>SetTag(row.Tag,false));Item(menu,"排除此 Tag",()=>SetTag(row.Tag,true));
        menu.Items.Add(new Separator());
        Item(menu,"对比两条 JSON",()=>{var pair=SelectedRows();if(pair.Length==2)CompareJson(pair[0].Message,pair[1].Message);},logs.Selection.Count==2);
        Item(menu,"模拟请求…",()=>OpenReplay(row));
        Item(menu,"复制选中日志",()=>_=CopyRows());
        Item(menu,"脱敏复制或导出…",()=>Redact(SelectedRows()));
    }
    void DetailMenu()
    {
        if(selected is not {} row)return;var menu=new ContextMenu();
        Item(menu,"模拟请求…",()=>OpenReplay(row));Item(menu,"脱敏复制或导出…",()=>Redact([row]));
        Item(menu,"只看此 Tag",()=>SetTag(row.Tag,false));Item(menu,"排除此 Tag",()=>SetTag(row.Tag,true));
        menu.Open(detailTitle);
    }
    void WorkspaceMenu()
    {
        var menu=new ContextMenu();
        if(!offline)Item(menu,"从现在开始",()=>MarkStart(Interlocked.Read(ref nextId)+1));
        if(buffer.Installation is {} mark)Item(menu,"从安装记录开始 · "+mark.Label,()=>MarkStart(mark.Id));
        if(buffer.StartId!=null)Item(menu,"显示此前日志",()=>MarkStart(null));
        Item(menu,"临时查看全部日志",()=>{contextRows=null;ShowScope(BaseRows.ToList(),"全部日志");});
        Item(menu,"崩溃与错误分组…",OpenGroups);
        Item(menu,"打开日志文件…    Ctrl+O",()=>_=OpenLog());
        Item(menu,"导出筛选结果…    Ctrl+Shift+S",()=>_=Export());
        Item(menu,"脱敏复制或导出…",()=>Redact(filtered.ToArray()),filtered.Count>0);
        if(!offline)
        {
            menu.Items.Add(new Separator());Item(menu,"管理会话缓存…",OpenSessions);
            Item(menu,"管理日志合并规则…",RuleEditor);Item(menu,"模拟请求与历史…",()=>OpenReplay(selected));
            Item(menu,"提取及解密 s…",()=>OpenReplay(selected,true));
            Item(menu,"关于 Logcat Mini",About);
        }
        menu.Open(scopeMenu);
    }
    async Task Export(bool fragment=false)
    {
        try
        {
            var snapshot=fragment?filtered.ToArray():scope==null?filtered.ToArray():FilteredRows().ToArray();
            await ExportRows(snapshot,false,SessionKey);
        }catch(Exception e){SetStatus(e.Message);}
    }
    async Task ExportRows(LogRecord[] snapshot,bool mask,(string Serial,string Package,string User) key)
    {
        if(exportCancellation!=null){SetStatus("已有导出任务。");return;}
        using var cancellation=CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        exportCancellation=cancellation;
        try
        {
            var file=await StorageProvider.SaveFilePickerAsync(new FilePickerSaveOptions{Title=$"导出 {snapshot.Length:N0} 条日志",SuggestedFileName=$"LogcatMini-{(mask?"masked-":"")}{DateTime.Now:yyyyMMdd-HHmmss}.log",DefaultExtension="log"});
            if(file==null)return;
            string path=file.TryGetLocalPath()??throw new IOException("请选择本机文件。");
            stopExport.IsVisible=true;
            var progress=new Progress<int>(n=>{if(exportCancellation==cancellation)SetStatus($"正在导出 {n:N0} / {snapshot.Length:N0}");});
            await Task.Run(()=>LogFiles.Export(path,snapshot,offline?"offline":key.Serial,offline?"":key.Package,mask,progress,cancellation.Token));
            SetStatus($"已导出 {snapshot.Length:N0} 条日志 · {path}");
        }catch(OperationCanceledException){SetStatus("已取消，原文件未更改。");}
        catch(Exception e){SetStatus("导出失败 · "+e.Message);}
        finally{stopExport.IsVisible=false;exportCancellation=null;}
    }
    static TextBox DocumentBox(string value="",bool readOnly=false)=>new(){Text=value,IsReadOnly=readOnly,AcceptsReturn=true,TextWrapping=TextWrapping.Wrap,MinHeight=78,FontFamily=Paint.Mono.FontFamily};
    void Redact(LogRecord[] rows)
    {
        if(rows.Length==0)return;
        var key=SessionKey;var win=Auxiliary("脱敏预览",880,610);
        var grid=new Grid{RowDefinitions=new RowDefinitions("Auto,*,Auto"),Margin=new Thickness(16)};
        At(grid,new TextBlock{Text=$"共 {rows.Length:N0} 条 · 最多预览 100 条 / 64 KiB。分享前请人工复核。",Margin=new Thickness(0,0,0,10)},0);
        At(grid,DocumentBox(LogFiles.RedactedText(rows,true),true),1);
        var info=new TextBlock{VerticalAlignment=VerticalAlignment.Center};
        At(grid,Wrap(Button("复制脱敏结果",async()=>{try{await Copy(await Task.Run(()=>LogFiles.RedactedText(rows,false)));win.Close();}catch(Exception e){info.Text=e.Message;}}),
            Button("脱敏导出…",()=>{win.Close();_=ExportRows(rows,true,key);}),info),2);
        win.Content=grid;win.Show(this);
    }
    void CompareJson(string left,string right)
    {
        var win=Auxiliary("JSON 对比",900,640);
        var grid=new Grid{RowDefinitions=new RowDefinitions("Auto,*"),Margin=new Thickness(16)};
        var ignore=new CheckBox{Content="忽略 time、ts、timestamp"};var doc=DocumentBox("",true);
        void Refresh(){try{var delta=LogAnalysis.Compare(left,right,ignore.IsChecked==true);doc.Text=delta.Count==0?"两份 JSON 一致。":string.Join(Environment.NewLine,delta);}catch(Exception e){doc.Text=e.Message;}}
        ignore.IsCheckedChanged+=(_,_)=>Refresh();At(grid,ignore,0);At(grid,doc,1);Refresh();win.Content=grid;win.Show(this);
    }
    void OpenGroups()
    {
        var owner=buffer;var win=Auxiliary("崩溃与错误分组 · 会话快照",860,560);var groups=LogAnalysis.Groups(BaseRows.ToArray());
        var list=new ListBox{ItemsSource=groups};var grid=new Grid{RowDefinitions=new RowDefinitions("Auto,*,Auto"),Margin=new Thickness(16)};
        void Show(bool last){if(list.SelectedItem is not LogAnalysis.ErrorGroup g)return;win.Close();if(owner!=buffer){SetStatus("会话已切换，请重新打开错误分组。");return;}ContextAround(last?g.Last:g.First);}
        At(grid,new TextBlock{Text=$"{groups.Count:N0} 组 · 按次数排序，查看首次或末次出现时的前后文。",Margin=new Thickness(0,0,0,12)},0);
        At(grid,list,1);At(grid,Horizontal(Button("首次",()=>Show(false)),Button("末次",()=>Show(true))),2);
        list.DoubleTapped+=(_,_)=>Show(false);win.Content=grid;win.Show(this);
    }
    async Task OpenLog(string? path=null)
    {
        try
        {
            if(path==null)path=(await StorageProvider.OpenFilePickerAsync(new(){Title="打开 UTF-8 日志",AllowMultiple=false,FileTypeFilter=[new("日志"){Patterns=["*.log","*.txt"]}]})).FirstOrDefault()?.TryGetLocalPath();
            if(path==null)return;
            var rules=prefs.MergeRules.ToArray();SetStatus("正在读取 "+Path.GetFileName(path));
            var data=await Task.Run(()=>LogFiles.Read(path,rules,lifetime.Token));
            if(!closing){new MainWindow(["--offline"],data,Path.GetFileName(path)).Show(this);SetStatus($"已打开 {data.Entries.Count:N0} 条离线日志");}
        }catch(Exception e){SetStatus("打开失败 · "+e.Message);}
    }
    string? DropPath(DragEventArgs e)
    {
        var files=e.DataTransfer.TryGetFiles()?.Take(2).ToArray();
        if(files?.Length!=1||files[0].TryGetLocalPath() is not {} path)return null;
        var ext=Path.GetExtension(path).ToLowerInvariant();
        return ext is ".txt" or ".log"||!offline&&ext==".apk"?path:null;
    }
    void OnFileDrag(object? sender,DragEventArgs e){e.DragEffects=DropPath(e)!=null?DragDropEffects.Copy:DragDropEffects.None;e.Handled=true;}
    void OnFileDrop(object? sender,DragEventArgs e)
    {
        if(DropPath(e) is not {} path)return;
        e.Handled=true;if(path.EndsWith(".apk",StringComparison.OrdinalIgnoreCase))_=InstallFile(path);else _=OpenLog(path);
    }
}
