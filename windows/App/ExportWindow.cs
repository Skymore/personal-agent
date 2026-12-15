using Microsoft.UI.Xaml.Controls;
using PersonalAgent.Core;
using Windows.Storage.Pickers;

namespace PersonalAgent;

sealed partial class MainWindow
{
    readonly Button export = new() { Content = "导出" };
    bool exporting;

    async Task ExportMeeting()
    {
        if (dialogOpen || exporting || Selected == null || library.Get(Selected.Id) is not { } meeting || meeting.Id == active?.Id) return;
        dialogOpen = true;
        try
        {
            var picker = new FileSavePicker
            {
                SuggestedFileName = string.Join("-", meeting.Title.Split(Path.GetInvalidFileNameChars())),
                SuggestedStartLocation = PickerLocationId.DocumentsLibrary
            };
            WinRT.Interop.InitializeWithWindow.Initialize(picker, WinRT.Interop.WindowNative.GetWindowHandle(this));
            if (!translations.ContainsKey(meeting.Id))
            {
                picker.FileTypeChoices.Add("Markdown 纪要与逐字稿", new[] { ".md" });
                picker.FileTypeChoices.Add("SRT 字幕", new[] { ".srt" });
                picker.FileTypeChoices.Add("WebVTT 字幕", new[] { ".vtt" });
            }
            if (HasMedia)
            {
                if (media.Audio)
                {
                    picker.FileTypeChoices.Add("MP3 混合音频", new[] { ".mp3" });
                    picker.FileTypeChoices.Add("M4A 混合音频", new[] { ".m4a" });
                }
                if (media.Video)
                    picker.FileTypeChoices.Add(media.Audio ? "MP4 录屏与混合音频" : "MP4 录屏", new[] { ".mp4" });
            }
            meeting = meeting with { Duration = media.Duration };
            var destination = await picker.PickSaveFileAsync();
            dialogOpen = false;
            if (destination == null || closed) return;
            var path = destination.Path;
            var folder = library.Folder(meeting.Id);
            exporting = true;
            export.IsEnabled = false;
            export.Content = "导出中…";
            var extension = Path.GetExtension(path).ToLowerInvariant();
            if (extension == ".mp4") await Task.Run(() => ScreenMovie.Export(folder, path, meeting.Duration));
            else
            {
                List<Cue> cues = extension is ".md" or ".srt" or ".vtt" ? await library.TranscriptAsync(meeting.Id) : [];
                await Task.Run(() => Export.Save(meeting, cues, folder, path));
            }
            if (!closed && capture == null) status.Text = "已导出 " + Path.GetFileName(path);
        }
        catch (Exception ex) { if (!closed) status.Text = "导出失败 · " + ex.Message; }
        finally
        {
            if (!exporting) dialogOpen = false;
            exporting = false;
            if (!closed) { export.Content = "导出"; Refresh(); }
        }
    }
}
