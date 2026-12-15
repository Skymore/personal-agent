using System.Runtime.InteropServices;

namespace PersonalAgent;

static class OpenAIKey
{
    const string Target = "PersonalAgent:OpenAI";
    const uint Generic = 1;
    const uint LocalMachine = 2;
    const int NotFound = 1168;

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct Credential
    {
        public uint Flags, Type;
        public string TargetName;
        public nint Comment;
        public System.Runtime.InteropServices.ComTypes.FILETIME LastWritten;
        public uint BlobSize;
        public nint Blob;
        public uint Persist, AttributeCount;
        public nint Attributes, TargetAlias;
        public string UserName;
    }

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool CredRead(string target, uint type, uint flags, out nint credential);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool CredWrite(ref Credential credential, uint flags);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool CredDelete(string target, uint type, uint flags);
    [DllImport("advapi32.dll")]
    static extern void CredFree(nint buffer);

    public static string Read()
    {
        if (!CredRead(Target, Generic, 0, out var buffer))
        {
            if (Marshal.GetLastWin32Error() == NotFound) return "";
            throw new InvalidOperationException("无法从 Windows 凭据管理器读取 OpenAI 密钥。");
        }
        try
        {
            var credential = Marshal.PtrToStructure<Credential>(buffer);
            return Marshal.PtrToStringUni(credential.Blob, (int)credential.BlobSize / 2) ?? "";
        }
        finally { CredFree(buffer); }
    }

    public static void Save(string key)
    {
        var item = new Credential
        {
            TargetName = Target, Type = Generic, Persist = LocalMachine, UserName = "OpenAI",
            BlobSize = (uint)key.Length * 2, Blob = Marshal.StringToCoTaskMemUni(key)
        };
        try
        {
            if (!CredWrite(ref item, 0)) throw new InvalidOperationException("无法将 OpenAI 密钥保存到 Windows 凭据管理器。");
        }
        finally { Marshal.ZeroFreeCoTaskMemUnicode(item.Blob); }
    }

    public static void Remove()
    {
        if (!CredDelete(Target, Generic, 0) && Marshal.GetLastWin32Error() != NotFound)
            throw new InvalidOperationException("无法删除 Windows 凭据管理器中的 OpenAI 密钥。");
    }
}
