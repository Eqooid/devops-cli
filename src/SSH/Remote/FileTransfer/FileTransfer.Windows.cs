using System;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;

public static class DevOpsFileTransfer
{
    private const uint GenericWrite = 0x40000000;
    private const uint DeleteAccess = 0x00010000;
    private const uint CreateNew = 1;
    private const uint NormalAttributes = 0x80;
    private const int FileRenameInfo = 3;
    private const int FileDispositionInfo = 4;

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
    private static extern SafeFileHandle CreateFileW(string path, uint access, uint share,
        IntPtr security, uint creation, uint flags, IntPtr template);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetFileInformationByHandle(SafeFileHandle file, int informationClass,
        IntPtr information, uint size);

    public static FileStream CreateStage(string path)
    {
        // Keep DELETE access and deny other opens while the temporary file is owned here.
        SafeFileHandle handle = CreateFileW(path, GenericWrite | DeleteAccess, 0, IntPtr.Zero,
            CreateNew, NormalAttributes, IntPtr.Zero);
        if (handle.IsInvalid)
        {
            int error = Marshal.GetLastWin32Error();
            handle.Dispose();
            throw new Win32Exception(error);
        }

        return new FileStream(handle, FileAccess.Write);
    }

    public static int Publish(SafeFileHandle file, string destination, bool overwrite)
    {
        // FILE_RENAME_INFO has a naturally aligned HANDLE and a variable-length UTF-16 name.
        byte[] name = Encoding.Unicode.GetBytes(destination);
        int lengthOffset = 2 * IntPtr.Size;
        int nameOffset = lengthOffset + sizeof(uint);
        int length = nameOffset + name.Length + sizeof(char);
        IntPtr info = Marshal.AllocHGlobal(length);
        try
        {
            Marshal.WriteInt32(info, overwrite ? 1 : 0);
            Marshal.WriteIntPtr(info, IntPtr.Size, IntPtr.Zero);
            Marshal.WriteInt32(info, lengthOffset, name.Length);
            Marshal.Copy(name, 0, IntPtr.Add(info, nameOffset), name.Length);
            Marshal.WriteInt16(info, length - sizeof(char), 0);
            return SetFileInformationByHandle(file, FileRenameInfo, info, (uint)length)
                ? 0 : Marshal.GetLastWin32Error();
        }
        finally
        {
            Marshal.FreeHGlobal(info);
        }
    }

    public static int Discard(SafeFileHandle file)
    {
        IntPtr info = Marshal.AllocHGlobal(1);
        try
        {
            Marshal.WriteByte(info, 1);
            return SetFileInformationByHandle(file, FileDispositionInfo, info, 1)
                ? 0 : Marshal.GetLastWin32Error();
        }
        finally
        {
            Marshal.FreeHGlobal(info);
        }
    }
}
