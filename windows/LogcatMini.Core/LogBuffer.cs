using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace LogcatMini.Core;

public sealed record MergeRule(string Name, string Pattern, bool IsRegex=false, string Tag="", double Seconds=2, bool RequireJson=false, bool Enabled=true)
{
    public override string ToString() => (Enabled ? "✓  " : "–  ") + Name;
    public Regex Compile()
    {
        if(string.IsNullOrWhiteSpace(Name) || string.IsNullOrWhiteSpace(Pattern) || Encoding.UTF8.GetByteCount(Pattern)>2048)
            throw new ArgumentException("请填写名称及规则，规则最长 2048 字节。");
        if(!double.IsFinite(Seconds) || Seconds is <0.1 or >30) throw new ArgumentException("时间跨度应为 0.1 到 30 秒。");
        string[] names=["key","index","total","body"];
        var expression=Pattern;
        if(!IsRegex)
        {
            if(names.Any(n=>Pattern.Split("{"+n+"}").Length!=2))
                throw new ArgumentException("模板需要各包含一次 {key}、{index}、{total}、{body}。");
            expression=string.Concat(Regex.Split(Pattern,@"(\{(?:key|index|total|body)\})").Select((part,i)=>
                i%2==0 ? Regex.Escape(part) : "(?<"+part[1..^1]+">"+(part switch{"{key}"=>".+?","{body}"=>".*",_=>"[0-9]+"})+")"));
        }
        var regex=new Regex(@"\A(?:"+expression+@")\z",RegexOptions.Singleline,TimeSpan.FromMilliseconds(10));
        if(names.Except(regex.GetGroupNames()).Any()) throw new ArgumentException("需要命名捕获组 key、index、total、body，可选 prefix。");
        return regex;
    }
}

/// Raw entries are retained for reversible merges. A logical row keeps its first ID.
public sealed class LogBuffer
{
    public List<LogRecord> Entries {get;}=[];
    public IReadOnlyList<LogRecord> Originals => originals;
    readonly List<LogRecord> originals=[];
    readonly List<(MergeRule Rule,Regex Pattern)> rules=[];
    public int ErrorCount {get;private set;}
    public long EstimatedBytes {get;private set;}
    public long? StartId {get;set;}
    public (long Id,string Label)? Installation {get;set;}
    public LogBuffer(IEnumerable<MergeRule>? custom=null)
    {
        foreach(var rule in custom??[]) if(rule.Enabled) rules.Add((rule,rule.Compile()));
    }
    public void Clear()
    {
        Entries.Clear();originals.Clear();StartId=null;Installation=null;EstimatedBytes=0;ErrorCount=0;
    }
    public int Append(IEnumerable<LogRecord> batch)
    {
        int changed=Entries.Count;
        foreach(var row in batch)
        {
            originals.Add(row);Entries.Add(row);if(row.Level>=Level.Error)ErrorCount++;
            EstimatedBytes+=128+Encoding.UTF8.GetByteCount(row.Raw);
            try{MergeTail();}catch(RegexMatchTimeoutException){ /* Keep original text. */ }
            changed=Math.Min(changed,Entries.Count-1);
        }
        return changed;
    }
    public LogBuffer Rebuilt(IEnumerable<MergeRule> custom,int? count=null)
    {
        var result=new LogBuffer(custom){StartId=StartId,Installation=Installation};
        result.Append(originals.Take(count??originals.Count));return result;
    }
    record Chunk(int Index,int? Total,string Key,string Prefix,string Body,int Style,double Seconds=2,bool Json=false);
    static Regex Marker(string pattern)=>new(@"\A"+pattern+@"\z",RegexOptions.Singleline,TimeSpan.FromMilliseconds(30));
    static readonly Regex Field=Marker(@"(.*?)\b([A-Za-z][A-Za-z0-9_]*)_part=([0-9]+)/([0-9]+)\s+\2=(.*)");
    static readonly Regex Envelope=Marker(@"((?:[A-Za-z][A-Za-z0-9_]*=\S+[\t ]+)*)part=([0-9]+)/([0-9]+)[\t ]+([A-Za-z][A-Za-z0-9_]*)=(.*)");
    static readonly Regex Sequence=Marker(@"(.*?\bseq=\S+)[\t ]+part=([0-9]+)/([0-9]+)[\t ](.*)");
    static readonly Regex Counted=Marker(@"\(([0-9]+)/([0-9]+)\)[\t ]?(.*)");
    static readonly Regex Zero=Marker(@"part_([0-9]+):[\t ]?(.*)");
    static int Number(string value)=>int.TryParse(value,NumberStyles.None,CultureInfo.InvariantCulture,out int i)?i:-1;
    Chunk? ParseChunk(LogRecord row)
    {
        if(row.Parts!=1 || row.Message.Length>2*1024*1024)return null;
        if(rules.Count==0&&!row.Message.Contains("part=")&&!row.Message.Contains("part_")&&!row.Message.Contains('('))return null;
        string t=row.DisplayMessage;
        for(int i=0;i<rules.Count;i++)
        {
            var (rule,regex)=rules[i];
            if(!row.Tag.Contains(rule.Tag,StringComparison.OrdinalIgnoreCase))continue;
            var g=regex.Match(t).Groups;
            int index=Number(g["index"].Value),total=Number(g["total"].Value);
            if(g["key"].Length>0&&g["body"].Success&&total is >=2 and <=256&&index>=1&&index<=total)
                return new(index,total,g["key"].Value,g["prefix"].Value,g["body"].Value,i,rule.Seconds,rule.RequireJson);
        }
        if(Envelope.Match(t) is {Success:true,Groups:var e})return new(Number(e[2].Value),Number(e[3].Value),e[1].Value,e[1].Value+e[4].Value+"=",e[5].Value,-1);
        if(Sequence.Match(t) is {Success:true,Groups:var s})return new(Number(s[2].Value),Number(s[3].Value),s[1].Value,s[1].Value+" ",s[4].Value,-2);
        if(Counted.Match(t) is {Success:true,Groups:var c})return new(Number(c[1].Value),Number(c[2].Value),"","",c[3].Value,-3);
        if(Zero.Match(t) is {Success:true,Groups:var z} && Number(z[1].Value) is >=0 and <256)return new(Number(z[1].Value)+1,null,"","",z[2].Value,-4,Json:true);
        if(Field.Match(t) is {Success:true,Groups:var f})return new(Number(f[3].Value),Number(f[4].Value),f[1].Value,f[1].Value+f[2].Value+"=",f[5].Value,-5);
        return null;
    }
    static bool Neighbors(LogRecord a,LogRecord b,LogRecord end,double seconds)=>
        a.Parts==1&&b.Parts==1&&a.Id+1==b.Id&&a.Pid==b.Pid&&a.Tid==b.Tid&&a.Tag==b.Tag&&a.Level==b.Level&&
        LogAnalysis.Interval(a,b)!=null&&LogAnalysis.Interval(a,end)?.TotalSeconds<=seconds;
    static bool CompleteJson(string text)
    {
        try{using var doc=JsonDocument.Parse(text,new JsonDocumentOptions{MaxDepth=256});return doc.RootElement.ValueKind is JsonValueKind.Object or JsonValueKind.Array;}
        catch(JsonException){return false;}
    }
    void Merge(int start,string message)
    {
        var rows=Entries.GetRange(start,Entries.Count-start);
        var merged=rows[0] with {Message=message,SourceIds=rows.Select(r=>r.Id).ToArray(),Raw=string.Join('\n',rows.Select(r=>r.Raw))};
        if(merged.Level>=Level.Error)ErrorCount-=rows.Count-1;
        Entries.RemoveRange(start,rows.Count);Entries.Add(merged);
    }
    void MergeTail()
    {
        var last=Entries[^1];var end=ParseChunk(last);
        if(end==null){if(last.Tag=="okhttp.OkHttpClient")MergeOkHttp(last);return;}
        int count=end.Total??end.Index,start=Entries.Count-count;
        if(count is <2 or >256||end.Index!=count||start<0)return;
        var payload=new StringBuilder();long bytes=0;
        for(int i=start;i<Entries.Count;i++)
        {
            var row=Entries[i];bytes+=Encoding.UTF8.GetByteCount(row.Raw);
            if(bytes>2*1024*1024 || (i>start&&!Neighbors(Entries[i-1],row,last,end.Seconds)))return;
            var p=i==Entries.Count-1?end:ParseChunk(row);
            if(p==null||p.Index!=i-start+1||p.Total!=end.Total||p.Key!=end.Key||p.Prefix!=end.Prefix||p.Style!=end.Style)return;
            payload.Append(p.Body);
        }
        if(!end.Json||CompleteJson(payload.ToString()))Merge(start,end.Prefix+payload);
    }
    void MergeOkHttp(LogRecord last)
    {
        var tail=last.Message.TrimEnd();
        if(tail.Length==0||tail[^1] is not ('}' or ']'))return;
        int start=Entries.Count-1,bytes=Encoding.UTF8.GetByteCount(last.Raw);
        while(start>0&&Neighbors(Entries[start-1],Entries[start],last,2))
        {
            var prev=Entries[start-1];string value=prev.Message.TrimStart();
            if(value.StartsWith("-->")||value.StartsWith("<--"))break;
            bytes+=Encoding.UTF8.GetByteCount(prev.Raw);
            if(bytes>2*1024*1024||Entries.Count-start>=256)return;
            start--;
        }
        // Track the outermost container across rows. A complete inner object is not a whole response.
        int candidate=-1;bool quoted=false,escape=false;
        var stack=new Stack<char>();var body=new StringBuilder();
        for(int i=start;i<Entries.Count;i++)
        {
            var text=Entries[i].Message;
            if(candidate<0)
            {
                if(text.TrimStart().FirstOrDefault() is not ('{' or '['))continue;
                candidate=i;quoted=escape=false;stack.Clear();body.Clear();
            }
            body.Append(text);
            foreach(char ch in text)
            {
                if(quoted){if(escape)escape=false;else if(ch=='\\')escape=true;else if(ch=='"')quoted=false;continue;}
                if(ch=='"')quoted=true;
                else if(ch is '{' or '[')stack.Push(ch=='{'?'}':']');
                else if(ch is '}' or ']' && (!stack.TryPop(out char close)||ch!=close)){candidate=-1;break;}
            }
            if(candidate>=0&&stack.Count==0&&!quoted)
            {
                if(candidate<i&&i==Entries.Count-1&&CompleteJson(body.ToString()))Merge(candidate,body.ToString());
                candidate=-1;
            }
        }
    }
}
