// Freestanding WebAssembly. There are no system calls or imported functions.
// Input: LE u32 file count followed by [name length, body length, name, body].
typedef unsigned int u32;
typedef unsigned char byte;
static u32 read32(const byte *p) {
    return p[0] | ((u32)p[1]<<8) | ((u32)p[2]<<16) | ((u32)p[3]<<24);
}
static byte *number(byte *p, u32 n) {
    if(n>=10) p=number(p,n/10);
    *p++=(byte)('0'+n%10);
    return p;
}
static byte *text(byte *p, const char *s) {
    while(*s) *p++=*s++;
    return p;
}
__attribute__((export_name("orange_run")))
int orange_run(const byte *src,u32 size,byte *dst,u32 cap) {
    if(size<4 || cap<64) return -1;
    u32 count=read32(src), total=0, todos=0;
    const byte *end=src+size;
    byte *out=dst;
    src+=4;
    for(u32 i=0;i<count;i++) {
        if(end-src<8) return -1;
        u32 name=read32(src),n=read32(src+4);
        src+=8;
        if(name>160 || n>65536 || end-src<name+n || cap-(out-dst)<name+128) return -1;
        for(u32 j=0;j<name;j++) *out++=*src++;
        u32 lines=n && src[n-1]!='\n', unfinished=0;
        for(u32 j=0;j<n;j++) {
            lines+=src[j]=='\n';
            if(j+4<=n && src[j]=='T' && src[j+1]=='O' && src[j+2]=='D' && src[j+3]=='O') unfinished++;
        }
        out=number(text(out,"  lines="),lines);
        out=number(text(out,"  TODO="),unfinished);
        *out++='\n';
        src+=n; total+=lines; todos+=unfinished;
    }
    if(src!=end) return -1;
    out=number(text(out,"total files="),count);
    out=number(text(out,"  lines="),total);
    out=number(text(out,"  TODO="),todos);
    *out++='\n';
    return (int)(out-dst);
}
