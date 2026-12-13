<Objs Version="1.1.0.1" xmlns="http://schemas.microsoft.com/powershell/2004/04">
<Obj RefId="0">
<TN RefId="0">
<T>System.Collections.Hashtable</T>
<T>System.Object</T>
</TN>
<DCT>
<En>
<S N="Key">TemplateType</S>
<S N="Value">Filter</S>
</En>
<En>
<S N="Key">AdditionalVF</S>
<S N="Value">split=2[left][right];[left]crop=iw/2:ih:0:0,format=gbrp16le,extractplanes=r[left_r];[right]crop=iw/2:ih:iw/2:0,format=gbrp16le,extractplanes=g+b[right_g][right_b];[right_g][right_b][left_r]mergeplanes=0x001020:gbrp16le,scale=iw*2:ih:flags=lanczos,setsar=1</S>
</En>
<En>
<S N="Key">AdditionalArgs</S>
<S N="Value">-metadata:s:v:0 stereo_mode=mono</S>
</En>
</DCT>
</Obj>
</Objs>
