import struct,sys,os,random
out=sys.argv[1]
def s(x): x=x.encode() if isinstance(x,str) else x; return struct.pack('<Q',len(x))+x
def kv(k,t,v): return s(k)+struct.pack('<I',t)+v
U32=lambda n:struct.pack('<I',n)
def arr(t,items): return U32(t)+struct.pack('<Q',len(items))+b''.join(items)
def model(fields,tensors,ver=3,pad=True,data=None):
    h=b'GGUF'+U32(ver)+struct.pack('<QQ',len(tensors),len(fields))+b''.join(fields)
    off=0; size=0
    for name,shape,tid,bytes_ in tensors:
        h+=s(name)+U32(len(shape))+b''.join(struct.pack('<Q',d) for d in shape)+U32(tid)+struct.pack('<Q',off)
        off+=(bytes_+31)//32*32
    h+=b'\0'*((32-len(h)%32)%32)
    return h+b'\0'*(off if data is None else data)
def w(n,b): open(os.path.join(out,n),'wb').write(b)
base=[kv('general.architecture',8,s('llama')),kv('llama.block_count',4,U32(4)),kv('llama.embedding_length',4,U32(256)),
 kv('llama.context_length',4,U32(8192)),kv('llama.attention.head_count',4,U32(8)),
 kv('general.name',8,s('Tiny \u202e evil\x07 name')),kv('general.file_type',4,U32(15)),
 kv('tokenizer.ggml.tokens',9,arr(8,[s('tok%d'%i) for i in range(1500)])),
 kv('tokenizer.chat_template',8,s('{% for m in messages %}\n\t{{m}}\u200b{% endfor %}')),
 kv('tokenizer.chat_template.tool_use',8,s('x'*500)),
 kv('f32',6,struct.pack('<f',0.1)),kv('tiny',6,struct.pack('<f',1e-5)),kv('f64',12,struct.pack('<d',10000.0)),kv('huge',12,struct.pack('<d',1e300)),
 kv('neg',1,struct.pack('<b',-3)),kv('flag',7,b'\1'),kv('long',8,s('é'*900)),kv('nums',9,arr(4,[U32(i) for i in range(20)]))]
ten=[('token_embd.weight',[256,1500],12,1500*144),('output.weight',[256,1500],1,768000),('blk.0.attn.weight',[256,256],0,262144),('odd',[10],99,40)]
w('good.gguf',model(base,ten))
w('cut.gguf',model(base,ten,data=100))
w('embed.gguf',model([kv('general.architecture',8,s('bert'))],ten[:1]))
w('unknownarch.gguf',model([kv('general.architecture',8,s('zzz'))],ten[:1]))
w('notensors.gguf',model(base,[]))
w('gemma.gguf',model([kv('general.architecture',8,s('gemma3')),kv('gemma3.block_count',4,U32(12)),kv('gemma3.embedding_length',4,U32(2048)),kv('gemma3.attention.head_count',4,U32(8)),kv('gemma3.attention.sliding_window',4,U32(1024)),kv('gemma3.context_length',4,U32(131072))],ten[:2]))
w('v1.gguf',model([],[],ver=1)); w('v9.gguf',model([],[],ver=9)); w('be.gguf',model([],[],ver=0x03000000))
w('dupe.gguf',model([base[0],base[0]],[])); w('list-in-list.gguf',model([kv('a',9,arr(9,[]))],[]))
w('badtype.gguf',model([kv('a',99,b'\0'*4)],[]))
w('manyfields.gguf',b'GGUF'+U32(3)+struct.pack('<QQ',0,10**12))
w('empty.gguf',b''); w('short.gguf',b'GGUF1234'); w('zeros.gguf',b'\0'*600); w('html.gguf',b'<!DOCTYPE html><html>'); w('lfs.gguf',b'version https://git-lfs.github.com/spec/v1\n'); w('zip.gguf',b'PK\x03\x04aaaa'); w('text.gguf',b'hello there'); w('ggml.gguf',b'lmgg....')
g=model(base,ten)
for i in range(1,60): w('trunc%02d.gguf'%i,g[:i*len(g[:20000])//60])
split=[kv('split.count',2,struct.pack('<H',3))]
w('m-00001-of-00003.gguf',model(base+split,ten[:2])); w('m-00002-of-00003.gguf',model(split,ten[2:]))
random.seed(1)
hdr=20000
for i in range(1500):
    b=bytearray(g[:])
    for _ in range(random.randint(1,4)):
        p=random.randrange(4,min(len(b),hdr)); b[p]=random.choice([0,1,9,127,255,random.randrange(256)])
    w('fuzz%04d.gguf'%i,bytes(b[:max(len(b)//1,0)]))
