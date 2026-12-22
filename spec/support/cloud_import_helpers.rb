module GoogleDriveHelpers
  def drive_metadata(content = "hello")
    { "id" => "drive-file-123", "name" => "sample.csv", "size" => content.bytesize.to_s,
      "mimeType" => "text/csv", "version" => "1", "md5Checksum" => Digest::MD5.hexdigest(content),
      "capabilities" => { "canDownload" => true } }
  end
end

module BoxHelpers
  def box_metadata(content = "hello")
    { "id" => "12345", "name" => "sample.csv", "size" => content.bytesize.to_s,
      "mimeType" => "text/csv", "version" => "6789", "sha1" => Digest::SHA1.hexdigest(content),
      "type" => "file", "canDownload" => true, "available" => true, "item_status" => "active" }
  end
end
