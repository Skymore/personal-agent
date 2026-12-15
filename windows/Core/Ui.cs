using System.Globalization;

namespace PersonalAgent.Core;

public static class Ui
{
    public static bool English { get; private set; }

    public static void SetLanguage(string language)
    {
        English = language switch
        {
            "zh-Hans" => false,
            "en" => true,
            _ => CultureInfo.CurrentUICulture.TwoLetterISOLanguageName != "zh"
        };
    }

    public static string T(string chinese, string english) => English ? english : chinese;
}
