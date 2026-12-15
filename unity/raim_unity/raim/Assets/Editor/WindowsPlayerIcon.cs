#if UNITY_EDITOR_WIN
using System;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using UnityEditor;
using UnityEditor.Callbacks;
using UnityEngine;

// Windows Player が最初のウィンドウを作る前から Flutter と同じアイコンにする。
// Standalone の PlayerSettings は macOS / Linux と共通なので変更しない。
internal static class WindowsPlayerIcon
{
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr BeginUpdateResource(string file, bool deleteExisting);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool UpdateResource(IntPtr handle, IntPtr type, IntPtr id,
        ushort language, byte[] data, int size);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool EndUpdateResource(IntPtr handle, bool discard);

    [PostProcessBuild]
    private static void Apply(BuildTarget target, string exe)
    {
        if (target != BuildTarget.StandaloneWindows64 && target != BuildTarget.StandaloneWindows) return;

        var path = Path.Combine(Application.dataPath, "../../../../windows/runner/resources/app_icon.ico");
        byte[] ico = File.ReadAllBytes(path);
        int count = BitConverter.ToUInt16(ico, 4);
        var group = new byte[6 + count * 14];
        Array.Copy(ico, group, 6);

        var handle = BeginUpdateResource(exe, false);
        if (handle == IntPtr.Zero) throw new Win32Exception();
        bool discard = true;
        try
        {
            // ICO の各エントリーの画像オフセットを RT_ICON のリソース ID に置き換える。
            for (ushort id = 1; id <= count; id++)
            {
                int entry = 6 + (id - 1) * 16;
                int dest = 6 + (id - 1) * 14;
                Array.Copy(ico, entry, group, dest, 12);
                Array.Copy(BitConverter.GetBytes(id), 0, group, dest + 12, 2);
                var image = new byte[BitConverter.ToInt32(ico, entry + 8)];
                Array.Copy(ico, BitConverter.ToInt32(ico, entry + 12), image, 0, image.Length);
                if (!UpdateResource(handle, (IntPtr)3, (IntPtr)id, 1033, image, image.Length))
                    throw new Win32Exception();
            }

            // Unity 6000.0 の Windows Player の RT_GROUP_ICON は 103 (en-US)。
            if (!UpdateResource(handle, (IntPtr)14, (IntPtr)103, 1033, group, group.Length))
                throw new Win32Exception();
            discard = false;
        }
        finally
        {
            if (!EndUpdateResource(handle, discard) && !discard) throw new Win32Exception();
        }
    }
}
#endif
