# read-only FAT12/16/32 lister: python fatlist.py image.img [regex]
import struct,sys,re,mmap
def walk(path):
    f=open(path,'rb'); d=mmap.mmap(f.fileno(),0,access=mmap.ACCESS_READ)
    bps,spc,res,nf,rootn,tot16=struct.unpack_from('<HBHBHH',d,11); fsz=struct.unpack_from('<H',d,22)[0]; tot=tot16 or struct.unpack_from('<I',d,32)[0]
    f32=fsz==0; fsz=fsz or struct.unpack_from('<I',d,36)[0]
    root=(res+nf*fsz)*bps; data=root+((rootn*32+bps-1)//bps)*bps
    ncl=(tot-data//bps)//spc; bits=32 if f32 else (12 if ncl<4085 else 16)
    def nxt(c):
        if bits==12:
            v=struct.unpack_from('<H',d,res*bps+c*3//2)[0]; return (v>>4) if c&1 else v&0xfff
        return struct.unpack_from('<H' if bits==16 else '<I',d,res*bps+c*bits//8)[0]&0x0fffffff
    end={12:0xff8,16:0xfff8,32:0x0ffffff8}[bits]
    def chain(c):
        out=b''; n=0
        while 2<=c<end and n<200000: o=data+(c-2)*spc*bps; out+=d[o:o+spc*bps]; c=nxt(c); n+=1
        return out
    def rd(buf,pre):
        lfn=''
        for i in range(0,len(buf),32):
            e=buf[i:i+32]
            if not e or e[0]==0: break
            if e[0]==0xE5: lfn=''; continue
            if e[11]==0x0F: lfn=(e[1:11]+e[14:26]+e[28:32]).decode('utf-16le','ignore').split('\0')[0]+lfn; continue
            sn=e[:8].decode('latin1').rstrip(); x=e[8:11].decode('latin1').rstrip()
            name=lfn or (sn+('.'+x if x else '')).lower(); lfn=''
            if name in ('.','..') or e[11]&8: continue
            c=struct.unpack_from('<H',e,26)[0]|(struct.unpack_from('<H',e,20)[0]<<16 if bits==32 else 0); size=struct.unpack_from('<I',e,28)[0]
            if e[11]&16: yield from rd(chain(c),pre+name+'/')
            else: yield pre+name,size
    yield from rd(chain(struct.unpack_from('<I',d,44)[0]) if f32 else d[root:data],'')
if __name__=='__main__':
    for n,s in walk(sys.argv[1]):
        if len(sys.argv)<3 or re.search(sys.argv[2],n,re.I): print(s,n)
