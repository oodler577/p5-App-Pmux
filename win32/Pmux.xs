#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <sddl.h>
#include <stdio.h>
#include <string.h>
#include "EXTERN.h"
#include "perl.h"
#include "XSUB.h"

#ifndef PIPE_REJECT_REMOTE_CLIENTS
#define PIPE_REJECT_REMOTE_CLIENTS 8
#endif
#define PMUX_PTY_ATTRIBUTE 0x00020016
#define PMUX_EXTENDED_STARTUP 0x00080000

typedef HRESULT (WINAPI *create_pc)(COORD,HANDLE,HANDLE,DWORD,HANDLE *);
typedef HRESULT (WINAPI *resize_pc)(HANDLE,COORD);
typedef VOID (WINAPI *close_pc)(HANDLE);
typedef BOOL (WINAPI *init_attrs)(void *,DWORD,DWORD,SIZE_T *);
typedef BOOL (WINAPI *set_attr)(void *,DWORD,DWORD_PTR,void *,SIZE_T,void *,SIZE_T *);
typedef VOID (WINAPI *drop_attrs)(void *);

typedef struct {
    STARTUPINFOW info;
    void *attributes;
} pmux_startup;

typedef struct {
    HANDLE console;
    HANDLE output;
    HANDLE input;
    HANDLE process;
} pmux_pane;

static create_pc create_console;
static resize_pc resize_console;
static close_pc close_console;
static init_attrs initialize_attributes;
static set_attr update_attribute;
static drop_attrs delete_attributes;

static void load_conpty(pTHX) {
    HMODULE kernel=GetModuleHandleA("kernel32.dll");
    if (create_console) return;
    create_console=(create_pc)GetProcAddress(kernel,"CreatePseudoConsole");
    resize_console=(resize_pc)GetProcAddress(kernel,"ResizePseudoConsole");
    close_console=(close_pc)GetProcAddress(kernel,"ClosePseudoConsole");
    initialize_attributes=(init_attrs)GetProcAddress(kernel,"InitializeProcThreadAttributeList");
    update_attribute=(set_attr)GetProcAddress(kernel,"UpdateProcThreadAttribute");
    delete_attributes=(drop_attrs)GetProcAddress(kernel,"DeleteProcThreadAttributeList");
    if (!create_console || !resize_console || !close_console ||
        !initialize_attributes || !update_attribute || !delete_attributes)
        croak("App::Pmux needs Windows ConPTY (Windows 10 1809 or newer)");
}

static WCHAR *wide(pTHX_ const char *bytes, int length, int *count) {
    int size=MultiByteToWideChar(CP_UTF8,0,bytes,length,NULL,0);
    WCHAR *result;
    if (!size && length)
        size=MultiByteToWideChar(CP_ACP,0,bytes,length,NULL,0);
    Newx(result,(size_t)size+1,WCHAR);
    if (size && !MultiByteToWideChar(CP_UTF8,0,bytes,length,result,size))
        MultiByteToWideChar(CP_ACP,0,bytes,length,result,size);
    result[size]=0;
    *count=size;
    return result;
}

static char *current_sid(pTHX) {
    HANDLE token;
    DWORD size=0;
    TOKEN_USER *user;
    char *sid=NULL;
    if (!OpenProcessToken(GetCurrentProcess(),TOKEN_QUERY,&token))
        croak("OpenProcessToken failed (%lu)",(unsigned long)GetLastError());
    GetTokenInformation(token,TokenUser,NULL,0,&size);
    user=(TOKEN_USER*)HeapAlloc(GetProcessHeap(),0,size);
    if (user && GetTokenInformation(token,TokenUser,user,size,&size))
        ConvertSidToStringSidA(user->User.Sid,&sid);
    if (user) HeapFree(GetProcessHeap(),0,user);
    CloseHandle(token);
    if (!sid) croak("Cannot identify Windows user");
    return sid;
}

static HANDLE local_pipe(pTHX_ const char *name,DWORD access) {
    PSECURITY_DESCRIPTOR descriptor=NULL;
    SECURITY_ATTRIBUTES security;
    char sddl[256];
    char *sid=current_sid(aTHX);
    HANDLE handle;
    _snprintf(sddl,sizeof sddl,"D:P(A;;GA;;;%s)",sid);
    sddl[sizeof sddl-1]=0;
    LocalFree(sid);
    if (!ConvertStringSecurityDescriptorToSecurityDescriptorA(sddl,SDDL_REVISION_1,&descriptor,NULL))
        croak("Cannot restrict pmux pipe permissions (%lu)",(unsigned long)GetLastError());
    security.nLength=sizeof security;
    security.lpSecurityDescriptor=descriptor;
    security.bInheritHandle=FALSE;
    handle=CreateNamedPipeA(name,access,PIPE_TYPE_BYTE|PIPE_READMODE_BYTE|PIPE_NOWAIT|
        PIPE_REJECT_REMOTE_CLIENTS,PIPE_UNLIMITED_INSTANCES,65536,65536,0,&security);
    LocalFree(descriptor);
    return handle;
}

static int connected(HANDLE handle) {
    DWORD err;
    if (ConnectNamedPipe(handle,NULL)) return 1;
    err=GetLastError();
    if (err==ERROR_PIPE_CONNECTED) return 1;
    if (err==ERROR_NO_DATA) DisconnectNamedPipe(handle);
    return 0;
}

static DWORD WINAPI close_pseudoconsole(LPVOID console) {
    close_console((HANDLE)console);
    return 0;
}

static void destroy_pane(pmux_pane *pane) {
    HANDLE worker;
    if (pane->input && pane->input!=INVALID_HANDLE_VALUE) CloseHandle(pane->input);
    if (pane->output && pane->output!=INVALID_HANDLE_VALUE) CloseHandle(pane->output);
    if (pane->console) {
        /* Before Windows 11 24H2 ClosePseudoConsole can wait for the
           console client. Keep that wait away from the session loop. */
        worker=CreateThread(NULL,0,close_pseudoconsole,pane->console,0,NULL);
        if (worker) CloseHandle(worker);
        else close_console(pane->console);
    }
    if (pane->process) CloseHandle(pane->process);
}

MODULE = App::Pmux  PACKAGE = App::Pmux::Win
PROTOTYPES: DISABLE

SV *
_endpoint()
  CODE:
    {
        char *sid=current_sid(aTHX);
        RETVAL=newSVpv("\\\\.\\pipe\\App-Pmux-",0);
        sv_catpv(RETVAL,sid);
        LocalFree(sid);
    }
  OUTPUT:
    RETVAL

UV
_mutex(name)
    const char *name
  CODE:
    {
        SV *id=newSVpv("Local\\App-Pmux-",0);
        HANDLE mutex;
        const char *base=strrchr(name,'\\');
        sv_catpv(id,base ? base+1 : name);
        mutex=CreateMutexA(NULL,FALSE,SvPV_nolen(id));
        SvREFCNT_dec(id);
        if (mutex && GetLastError()==ERROR_ALREADY_EXISTS) { CloseHandle(mutex); mutex=NULL; }
        RETVAL=PTR2UV(mutex);
    }
  OUTPUT:
    RETVAL

UV
_listen(name)
    const char *name
  CODE:
    {
        HANDLE h=local_pipe(aTHX_ name,PIPE_ACCESS_DUPLEX);
        if (h==INVALID_HANDLE_VALUE) croak("Cannot create pmux named pipe (%lu)",(unsigned long)GetLastError());
        RETVAL=PTR2UV(h);
    }
  OUTPUT:
    RETVAL

int
_connected(handle)
    UV handle
  CODE:
    RETVAL=connected(INT2PTR(HANDLE,handle));
  OUTPUT:
    RETVAL

UV
_connect(name)
    const char *name
  CODE:
    {
        HANDLE h=CreateFileA(name,GENERIC_READ|GENERIC_WRITE,0,NULL,OPEN_EXISTING,0,NULL);
        DWORD mode=PIPE_READMODE_BYTE|PIPE_NOWAIT;
        if (h!=INVALID_HANDLE_VALUE && !SetNamedPipeHandleState(h,&mode,NULL,NULL)) {
            CloseHandle(h);
            h=INVALID_HANDLE_VALUE;
        }
        RETVAL=h==INVALID_HANDLE_VALUE ? 0 : PTR2UV(h);
    }
  OUTPUT:
    RETVAL

void
_close(handle)
    UV handle
  CODE:
    CloseHandle(INT2PTR(HANDLE,handle));

int
_ready(handle)
    UV handle
  CODE:
    {
        DWORD available=0;
        RETVAL=!PeekNamedPipe(INT2PTR(HANDLE,handle),NULL,0,NULL,&available,NULL) || available>0;
    }
  OUTPUT:
    RETVAL

SV *
_read(handle)
    UV handle
  CODE:
    {
        DWORD bytes=0,got=0;
        HANDLE pipe=INT2PTR(HANDLE,handle);
        char buffer[16384];
        if (!PeekNamedPipe(pipe,NULL,0,NULL,&bytes,NULL)) RETVAL=newSVpvn("",0);
        else if (!bytes) RETVAL=newSV(0);
        else if (ReadFile(pipe,buffer,bytes>sizeof buffer ? sizeof buffer : bytes,&got,NULL))
            RETVAL=newSVpvn(buffer,got);
        else RETVAL=newSVpvn("",0);
    }
  OUTPUT:
    RETVAL

IV
_write(handle,data)
    UV handle
    SV *data
  CODE:
    {
        STRLEN length;
        const char *bytes=SvPVbyte(data,length);
        DWORD count=0;
        if (WriteFile(INT2PTR(HANDLE,handle),bytes,(DWORD)length,&count,NULL)) RETVAL=count;
        else RETVAL=(GetLastError()==ERROR_NO_DATA || GetLastError()==ERROR_PIPE_BUSY) ? 0 : -1;
    }
  OUTPUT:
    RETVAL

void
_daemon(command, cwd)
    const char *command
    const char *cwd
  CODE:
    {
        STARTUPINFOW si;
        PROCESS_INFORMATION pi;
        WCHAR *cmd,*dir;
        int unused;
        BOOL ok;
        DWORD error;
        ZeroMemory(&si,sizeof(si)); si.cb=sizeof(si);
        cmd=wide(aTHX_ command,(int)strlen(command),&unused);
        dir=wide(aTHX_ cwd,(int)strlen(cwd),&unused);
        ok=CreateProcessW(NULL,cmd,NULL,NULL,FALSE,DETACHED_PROCESS|CREATE_NEW_PROCESS_GROUP,
                          NULL,dir,&si,&pi);
        error=GetLastError();
        Safefree(cmd); Safefree(dir);
        if (!ok) croak("Cannot launch detached pmux server (%lu)",(unsigned long)error);
        CloseHandle(pi.hThread); CloseHandle(pi.hProcess);
    }

void
_spawn(command,cwd,columns,rows)
    const char *command
    const char *cwd
    int columns
    int rows
  PPCODE:
    {
        static LONG serial=0;
        char name[120];
        pmux_pane *pane;
        pmux_startup si;
        PROCESS_INFORMATION pi;
        SIZE_T actual=0;
        HANDLE input=INVALID_HANDLE_VALUE,output=INVALID_HANDLE_VALUE;
        WCHAR *cmd=NULL,*dir=NULL;
        DWORD error=0;
        HRESULT hr=0;
        const char *operation="CreatePipe";
        BOOL attrs_ready=FALSE;
        COORD size;
        int unused;

        load_conpty(aTHX);
        Newxz(pane,1,pmux_pane);
        ZeroMemory(&si,sizeof si);
        size.X=(SHORT)columns; size.Y=(SHORT)rows;
        if (!CreatePipe(&pane->output,&output,NULL,65536)) goto fail;
        _snprintf(name,sizeof name,"\\\\.\\pipe\\App-Pmux-pty-%lu-%ld",
            (unsigned long)GetCurrentProcessId(),(long)InterlockedIncrement(&serial));
        operation="create pane input pipe";
        pane->input=local_pipe(aTHX_ name,PIPE_ACCESS_OUTBOUND);
        if (pane->input==INVALID_HANDLE_VALUE) goto fail;
        input=CreateFileA(name,GENERIC_READ,0,NULL,OPEN_EXISTING,0,NULL);
        if (input==INVALID_HANDLE_VALUE || !connected(pane->input)) goto fail;
        operation="CreatePseudoConsole";
        hr=create_console(size,input,output,0,&pane->console);
        if (FAILED(hr)) goto fail;
        operation="InitializeProcThreadAttributeList";
        initialize_attributes(NULL,1,0,&actual);
        if (!actual) goto fail;
        si.attributes=HeapAlloc(GetProcessHeap(),0,actual);
        if (!si.attributes || !initialize_attributes(si.attributes,1,0,&actual)) goto fail;
        attrs_ready=TRUE;
        operation="UpdateProcThreadAttribute";
        if (!update_attribute(si.attributes,0,PMUX_PTY_ATTRIBUTE,pane->console,
                              sizeof(HANDLE),NULL,NULL)) goto fail;
        cmd=wide(aTHX_ command,(int)strlen(command),&unused);
        dir=wide(aTHX_ cwd,(int)strlen(cwd),&unused);
        operation="CreateProcessW";
        si.info.cb=sizeof si;
        /* The new process must get the pseudoconsole's standard handles
           even when the parent was launched with redirected output. */
        si.info.dwFlags=STARTF_USESTDHANDLES;
        if (!CreateProcessW(NULL,cmd,NULL,NULL,FALSE,PMUX_EXTENDED_STARTUP,NULL,dir,&si.info,&pi))
            goto fail;
        pane->process=pi.hProcess;
        CloseHandle(pi.hThread);
        CloseHandle(input); CloseHandle(output);
        delete_attributes(si.attributes);
        HeapFree(GetProcessHeap(),0,si.attributes);
        Safefree(cmd); Safefree(dir);
        EXTEND(SP,4);
        PUSHs(sv_2mortal(newSVuv(PTR2UV(pane))));
        PUSHs(sv_2mortal(newSVuv(PTR2UV(pane->output))));
        PUSHs(sv_2mortal(newSVuv(PTR2UV(pane->input))));
        PUSHs(sv_2mortal(newSVuv(pi.dwProcessId)));
        XSRETURN(4);
    fail:
        error=GetLastError();
        if (attrs_ready) delete_attributes(si.attributes);
        if (si.attributes) HeapFree(GetProcessHeap(),0,si.attributes);
        if (cmd) Safefree(cmd);
        if (dir) Safefree(dir);
        if (input!=INVALID_HANDLE_VALUE) CloseHandle(input);
        if (output!=INVALID_HANDLE_VALUE) CloseHandle(output);
        destroy_pane(pane);
        Safefree(pane);
        croak("%s failed (Windows error %lu, HRESULT 0x%08lx)",operation,
              (unsigned long)error,(unsigned long)hr);
    }

int
_finished(pointer)
    UV pointer
  CODE:
    {
        pmux_pane *pane=INT2PTR(pmux_pane*,pointer);
        RETVAL=WaitForSingleObject(pane->process,0)==WAIT_OBJECT_0;
    }
  OUTPUT:
    RETVAL

int
_resize(pointer,columns,rows)
    UV pointer
    int columns
    int rows
  CODE:
    {
        COORD size;
        pmux_pane *pane=INT2PTR(pmux_pane*,pointer);
        size.X=(SHORT)columns; size.Y=(SHORT)rows;
        RETVAL=SUCCEEDED(resize_console(pane->console,size));
    }
  OUTPUT:
    RETVAL

void
_stop(pointer)
    UV pointer
  CODE:
    {
        pmux_pane *pane=INT2PTR(pmux_pane*,pointer);
        destroy_pane(pane);
        Safefree(pane);
    }

int
_interactive()
  CODE:
    {
        DWORD mode;
        RETVAL=GetConsoleMode(GetStdHandle(STD_INPUT_HANDLE),&mode) &&
               GetConsoleMode(GetStdHandle(STD_OUTPUT_HANDLE),&mode);
    }
  OUTPUT:
    RETVAL

UV
_size()
  CODE:
    {
        CONSOLE_SCREEN_BUFFER_INFO info;
        RETVAL=0;
        if (GetConsoleScreenBufferInfo(GetStdHandle(STD_OUTPUT_HANDLE),&info))
            RETVAL=(UV)(info.srWindow.Right-info.srWindow.Left+1) |
                  ((UV)(info.srWindow.Bottom-info.srWindow.Top+1)<<16);
    }
  OUTPUT:
    RETVAL

void
_raw()
  PPCODE:
    {
        HANDLE input=GetStdHandle(STD_INPUT_HANDLE),output=GetStdHandle(STD_OUTPUT_HANDLE);
        DWORD inmode,outmode;
        if (!GetConsoleMode(input,&inmode) || !GetConsoleMode(output,&outmode))
            croak("An interactive Windows console is required");
        if (!SetConsoleMode(output,outmode|0x0001|0x0004))
            croak("Cannot enable Windows VT output (%lu)",(unsigned long)GetLastError());
        if (!SetConsoleMode(input,(inmode & ~(0x0200|0x0040|0x0007))|0x0080|0x0010|0x0008)) {
            DWORD error=GetLastError();
            SetConsoleMode(output,outmode);
            croak("Cannot enable Windows console input (%lu)",(unsigned long)error);
        }
        EXTEND(SP,2);
        PUSHs(sv_2mortal(newSVuv(inmode)));
        PUSHs(sv_2mortal(newSVuv(outmode)));
    }

void
_restore(inmode,outmode)
    UV inmode
    UV outmode
  CODE:
    SetConsoleMode(GetStdHandle(STD_INPUT_HANDLE),(DWORD)inmode);
    SetConsoleMode(GetStdHandle(STD_OUTPUT_HANDLE),(DWORD)outmode);

int
_display(data)
    SV *data
  CODE:
    {
        STRLEN length;
        DWORD written;
        int count,pos=0;
        const char *bytes=SvPVbyte(data,length);
        WCHAR *chars=wide(aTHX_ bytes,(int)length,&count);
        HANDLE screen=GetStdHandle(STD_OUTPUT_HANDLE);
        while (pos<count && WriteConsoleW(screen,chars+pos,count-pos>8192?8192:count-pos,&written,NULL) && written)
            pos+=(int)written;
        Safefree(chars);
        RETVAL=pos==count;
    }
  OUTPUT:
    RETVAL

int
_input_ready()
  CODE:
    {
        DWORD count=0;
        RETVAL=GetNumberOfConsoleInputEvents(GetStdHandle(STD_INPUT_HANDLE),&count) && count>0;
    }
  OUTPUT:
    RETVAL

SV *
_input()
  CODE:
    {
        HANDLE input=GetStdHandle(STD_INPUT_HANDLE);
        INPUT_RECORD records[64];
        DWORD count=0,i=0;
        static DWORD buttons=0;
        static WCHAR high_surrogate=0;
        RETVAL=newSVpvn("",0);
        if (PeekConsoleInputW(input,records,64,&count) && count &&
            !ReadConsoleInputW(input,records,count,&count)) count=0;
        for (; i<count; i++) {
            if (records[i].EventType==KEY_EVENT) {
                KEY_EVENT_RECORD *key=&records[i].Event.KeyEvent;
                const char *sequence=NULL;
                WCHAR chars[2], ch=key->uChar.UnicodeChar;
                int length=0;
                char utf8[8];
                unsigned n;
                if (!key->bKeyDown) continue;
                switch (key->wVirtualKeyCode) {
                    case VK_UP: sequence="\033[A"; break;
                    case VK_DOWN: sequence="\033[B"; break;
                    case VK_RIGHT: sequence="\033[C"; break;
                    case VK_LEFT: sequence="\033[D"; break;
                    case VK_HOME: sequence="\033[H"; break;
                    case VK_END: sequence="\033[F"; break;
                    case VK_PRIOR: sequence="\033[5~"; break;
                    case VK_NEXT: sequence="\033[6~"; break;
                    case VK_DELETE: sequence="\033[3~"; break;
                    case VK_BACK: sequence="\177"; break;
                }
                if (sequence) {
                    for (n=0;n<key->wRepeatCount;n++) sv_catpv(RETVAL,sequence);
                    continue;
                }
                if (!ch && key->wVirtualKeyCode==VK_SPACE &&
                    (key->dwControlKeyState&(LEFT_CTRL_PRESSED|RIGHT_CTRL_PRESSED))) {
                    sv_catpvn(RETVAL,"",1); continue;
                }
                if (ch>=0xd800 && ch<=0xdbff) { high_surrogate=ch; continue; }
                if (ch>=0xdc00 && ch<=0xdfff && high_surrogate) { chars[0]=high_surrogate; chars[1]=ch; length=2; }
                else if (ch) { chars[0]=ch; length=1; }
                high_surrogate=0;
                if (length) {
                    length=WideCharToMultiByte(CP_UTF8,0,chars,length,utf8,sizeof utf8,NULL,NULL);
                    for (n=0;n<key->wRepeatCount;n++) sv_catpvn(RETVAL,utf8,length);
                }
            } else if (records[i].EventType==MOUSE_EVENT) {
                MOUSE_EVENT_RECORD *m=&records[i].Event.MouseEvent;
                DWORD current=m->dwButtonState&FROM_LEFT_1ST_BUTTON_PRESSED;
                char code[60],end='M';
                int value,x=m->dwMousePosition.X+1,y=m->dwMousePosition.Y+1;
                CONSOLE_SCREEN_BUFFER_INFO info;
                if (GetConsoleScreenBufferInfo(GetStdHandle(STD_OUTPUT_HANDLE),&info)) {
                    x-=info.srWindow.Left; y-=info.srWindow.Top;
                }
                if (x<1 || y<1) continue;
                if (m->dwEventFlags==MOUSE_WHEELED) value=(SHORT)HIWORD(m->dwButtonState)>0?64:65;
                else if (current && buttons && m->dwEventFlags==MOUSE_MOVED) value=32;
                else if (current!=buttons) { value=0; end=current?'M':'m'; }
                else continue;
                buttons=current;
                _snprintf(code,sizeof code,"\033[<%d;%d;%d%c",value,x,y,end);
                sv_catpv(RETVAL,code);
            }
        }
    }
  OUTPUT:
    RETVAL

int
_clipboard(data)
    SV *data
  CODE:
    {
        STRLEN length;
        int count;
        WCHAR *chars;
        const char *bytes=SvPVbyte(data,length);
        HGLOBAL block;
        WCHAR *target;
        HWND window=CreateWindowExW(0,L"STATIC",L"",0,0,0,0,0,HWND_MESSAGE,NULL,NULL,NULL);
        RETVAL=0;
        if (window && OpenClipboard(window)) {
            chars=wide(aTHX_ bytes,(int)length,&count);
            block=GlobalAlloc(GMEM_MOVEABLE,((size_t)count+1)*sizeof(WCHAR));
            if (block) {
                target=(WCHAR*)GlobalLock(block);
                if (target) {
                    CopyMemory(target,chars,((size_t)count+1)*sizeof(WCHAR));
                    GlobalUnlock(block);
                    if (EmptyClipboard() && SetClipboardData(CF_UNICODETEXT,block)) RETVAL=1;
                }
                if (!RETVAL) GlobalFree(block);
            }
            Safefree(chars);
            CloseClipboard();
        }
        if (window) DestroyWindow(window);
    }
  OUTPUT:
    RETVAL
