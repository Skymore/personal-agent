using System.Text.Json;

namespace PersonalAgent;

sealed class Preferences
{
    static readonly string FilePath = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
        "PersonalAgent", "settings.json");

    public PersonalAgent.Core.CloudSettings Cloud { get; set; } = new();
    public string Microphone { get; set; } = "";
    public string InterfaceLanguage { get; set; } = "system";
    public string Appearance { get; set; } = "system";
    public int MediaLimitGB { get; set; }
    public bool Calendar { get; set; }
    public string CaptionMode { get; set; } = "双语";
    public bool Captions { get; set; } = true;
    public bool ClickThrough { get; set; }
    public bool HideTray { get; set; }
    public bool HideTaskbar { get; set; }
    public int Size { get; set; } = 20;
    public int Opacity { get; set; } = 85;

    public static Preferences Load() => File.Exists(FilePath)
        ? JsonSerializer.Deserialize<Preferences>(File.ReadAllText(FilePath)) ?? new() : new();

    public void Save()
    {
        File.WriteAllText(FilePath + ".tmp", JsonSerializer.Serialize(this));
        File.Move(FilePath + ".tmp", FilePath, true);
    }
}
